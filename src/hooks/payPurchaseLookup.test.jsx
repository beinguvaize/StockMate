import { readFileSync } from 'node:fs';
import React, { act } from 'react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { installMiniDom } from '../test/miniDom';
import { payOutcome } from '../components/suppliers/payOutcome';
import { billPaymentFailure } from '../pages/purchases/lib/billEditPayment';

/** Pay on the Purchases list, in the supplier ledger and in Edit bill: one press, whose request may reach the server twice. */
const server = vi.hoisted(() => ({ answer: null, row: null, lookups: [], sent: [], reads: 0 }));
vi.mock('../lib/offline/mode.js', async (orig) => ({ ...(await orig()), localFirstEnabled: () => false }));
vi.mock('../lib/offline/hookAdapter', () => ({
  readCacheThenRevalidate: async (table) => { if (table === 'purchases') server.reads += 1; return []; },
  isElectron: () => false, fetchWithCache: async () => ({ data: [] }),
}));
vi.mock('../lib/supabase', () => {
  const chain = new Proxy(() => chain, { get: (_t, k) => (k === 'then' ? (ok) => Promise.resolve({ data: [], error: null }).then(ok) : chain) });
  const payments = { select: () => ({ eq: (_c, id) => ({ maybeSingle: async () => { server.lookups.push(id); return server.row(id); } }) }) };
  return {
    supabase: { ...chain, from: (table) => (table === 'supplier_payments' ? payments : chain), channel: () => chain, rpc: async () => ({ data: null, error: null }) },
    restRpc: async (fn, params) => { server.sent.push([fn, params]); return server.answer; },
    restInsert: vi.fn(), restUpdate: vi.fn(),
  };
});
vi.mock('../context/AuthContext', () => ({ useAuth: () => ({ currentUser: { id: 'u1' } }) }));
vi.mock('../lib/realtime', () => ({ realtimeEnabled: () => false }));
vi.mock('./useRefetchOnFocus', () => ({ default: () => {} }));
vi.mock('./useFreshness', () => ({ useFreshness: () => ({}), useReadOwner: () => null, focusRefresh: () => {} }));
vi.mock('../lib/moneyGate', async (orig) => ({ ...(await orig()), holdGate: () => ({ held: false }) }));

const TAKEN = { code: '23505', message: 'duplicate key value violates unique constraint "supplier_payments_pkey"' };
const OWES_LESS = { code: 'P0001', message: 'That is more than this bill still owes: 0.00 due, 100.00 offered. Record the extra as an on-account payment instead.' };
const found = (more) => (id) => ({ data: { id, amount: '100.00', purchase_id: 'P1', deleted_at: null, ...more }, error: null });
const nothing = () => ({ data: null, error: null });
const unread = () => ({ data: null, error: { message: 'upstream request timeout' } });

let dom; let root; let hook;
beforeEach(async () => {
  dom = installMiniDom(); globalThis.IS_REACT_ACT_ENVIRONMENT = true;
  Object.assign(server, { answer: { data: null, error: null }, row: nothing, lookups: [], sent: [], reads: 0 });
  const { createRoot } = await import('react-dom/client');
  const { usePurchases } = await import('./usePurchases.js');
  const Probe = () => { const h = usePurchases('A', { withReturns: false, withPayments: false }); React.useEffect(() => { hook = h; }); return null; };
  root = createRoot(dom.container);
  await act(async () => { root.render(<Probe />); await new Promise((r) => { setTimeout(r, 5); }); });
});
afterEach(async () => { await act(async () => root.unmount()); dom.cleanup(); });

const pay = async (error, row, more) => {
  Object.assign(server, { answer: { data: null, error }, row });
  let res;
  await act(async () => { res = await hook.payPurchase({ supplierId: 'S1', purchaseId: 'P1', amount: 100, ...more }); });
  return res;
};

describe('payPurchase: a refusal is looked up once', () => {
  it.each([['the id is taken', TAKEN], ['the bill owes less', OWES_LESS]])('%s, by our own payment: it is recorded', async (_n, error) => {
    const before = server.reads;
    const res = await pay(error, found());
    expect(res).toEqual({ success: true, id: server.sent[0][1].p_id, found: true });
    expect(server.lookups).toEqual([res.id]);
    expect(server.sent).toHaveLength(1);
    expect(server.reads).toBeGreaterThan(before);   // the list shows the payment
  });

  it('nothing is there: the server\'s own words, as before', async () => {
    const res = await pay(OWES_LESS, nothing);
    expect(res).toMatchObject({ error: OWES_LESS });
    expect(server.lookups).toHaveLength(1);
  });

  it('the id is taken and the lookup gives no answer: it may have been recorded', async () => {
    const { error } = await pay(TAKEN, unread);
    expect(payOutcome(error, { line: true })).toMatchObject({ unconfirmed: true, canRetry: false });
    expect(billPaymentFailure(error, { amount: 100 }).maySaved).toBe(true);
  });

  it('"owes less" and the lookup gives no answer: never "not saved", it may have been recorded', async () => {
    const { error } = await pay(OWES_LESS, unread);
    expect(payOutcome(error, { line: true })).toMatchObject({ unconfirmed: true, canRetry: false });
    expect(billPaymentFailure(error, { amount: 100 }).text).not.toMatch(/not recorded/);
  });

  it.each([
    ['no answer in time', () => new Promise((_r, no) => { no(new Error('Request timed out. Check your connection.')); }), /looking the payment up took too long/],
    ['dropped at once', () => { throw new TypeError('Failed to fetch'); }, /could not be reached to look the payment up/],
    ['refused', () => ({ data: null, error: { code: '42501', message: 'permission denied for table supplier_payments' } }), /the payment could not be looked up: permission denied/],
  ])('the lookup itself failed, %s: that is what is said, and the payment stays "may have been saved"', async (_n, row, words) => {
    const { error } = await pay(OWES_LESS, row);
    const { unconfirmed, text } = payOutcome(error, { line: true });
    expect(unconfirmed).toBe(true); expect(text).toMatch(words);
    expect(billPaymentFailure(error, { amount: 100 }).maySaved).toBe(true);
  });

  it.each([['of another bill', found({ purchase_id: 'P9' })], ['that is not shown', nothing]])('the id is taken by a payment %s: not ours, and not called deleted', async (_n, row) => {
    const { error } = await pay(TAKEN, row);
    const { unconfirmed, text } = payOutcome(error, { line: true });
    expect(unconfirmed).toBe(false);
    expect(text).toContain('another payment under the same number');
    expect(text).not.toMatch(/deleted since|duplicate key|pkey/);
  });

  it('recorded and deleted since: said so, without the name of a database rule', async () => {
    const { error } = await pay(TAKEN, found({ deleted_at: '2026-12-01T00:00:00Z' }));
    const { text } = payOutcome(error, { line: true });
    expect(text).toContain('deleted since');
    expect(text).not.toMatch(/duplicate key|pkey/);
  });

  it('no answer to the payment itself: not looked up, it may still be on its way', async () => {
    const silent = { message: 'upstream request timeout', status: 504 };
    expect(await pay(silent, found())).toMatchObject({ error: silent });
    expect(server.lookups).toEqual([]);
  });

  it('signed out, so nothing was sent: said as it is, not looked up', async () => {
    const words = /'(Your session has expired\.[^']*)'/.exec(readFileSync('src/lib/supabase.js', 'utf8'))[1];
    const error = new Error(words);
    expect(await pay(error, unread)).toMatchObject({ error });
    expect(server.lookups).toEqual([]);
    expect(payOutcome(error, { line: true })).toMatchObject({ unconfirmed: false });
  });

  it.each([['signed out, says the server', { code: 'PGRST303', status: 401, message: 'JWT expired' }], ['too busy', { code: 'PGRST003', status: 504, message: 'Timed out acquiring connection from connection pool.' }]])('%s: it may be the answer to a second arrival, so it is looked up', async (_n, error) => {
    expect((await pay(error, found())).success).toBe(true);
    expect(payOutcome((await pay(error, unread)).error, { line: true }).unconfirmed).toBe(true);
  });

  it('a caller with its own id looks it up itself: the server\'s answer goes through', async () => {
    expect(await pay(TAKEN, found(), { attemptId: 'mine' })).toMatchObject({ error: TAKEN });
    expect(server.lookups).toEqual([]);
  });
});
