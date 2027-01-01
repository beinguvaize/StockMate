import { installMiniDom } from '../test/miniDom.js';
import React from 'react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

/** Pay EMI when the answer is lost: the real page and its hook; only the server is a stand-in. */
const S = vi.hoisted(() => ({ rows: [], calls: [], answer: 'ok', reachable: true, said: [], gate: null }));
const T = 't1';
const ACCOUNTS = [
  { id: 'C', tenant_id: T, type: 'CASH', name: 'Cash in hand', is_default: true },
  { id: 'B1', tenant_id: T, type: 'BANK', name: 'Current account', is_default: true },
  { id: 'L', tenant_id: T, type: 'LOAN', name: 'Shop loan', loan_principal: 10000, loan_rate: 12, loan_tenure_months: 10, loan_emi: 1000 },
];
vi.mock('../lib/supabase', () => {
  /** pay_loan_emi: one payment per id; a resend gets the first one back. */
  const pay = async (_fn, p) => {
    S.calls.push(p);
    if (S.answer === 'dead') return { data: null, error: { message: 'TypeError: Failed to fetch' } };
    const id = `ATX-EMI-${p.p_key}`;
    const old = S.rows.find((r) => r.id === id);
    if (!old) S.rows.push({ id, tenant_id: 't1', account_id: p.p_from_account_id, direction: 'OUT', amount: p.p_amount, ref_type: 'LOAN_EMI', ref_id: 'L', date: p.p_date, created_at: new Date().toISOString() });
    await S.gate;
    if (S.answer === 'lost') return { data: null, error: { message: 'TypeError: Failed to fetch' } };
    return { data: { ok: true, replay: !!old, transaction_id: id, amount: (old || S.rows.at(-1)).amount, interest: 0, principal: 0 }, error: null, status: 200 };
  };
  const from = (table) => {
    const where = {};
    const q = { select: () => q, is: () => q, order: () => q, range: () => q, limit: () => q, eq: (k, v) => { where[k] = v; return q; },
      then: (ok, no) => Promise.resolve({ data: (table === 'accounts' ? ACCOUNTS : S.rows).filter((r) => !where.id || r.id === where.id).map((r) => ({ ...r })), error: null }).then(ok, no) };
    return q;
  };
  return { supabase: { rpc: pay, from }, restInsert: vi.fn(), restUpdate: vi.fn(), probeConnectivity: async () => S.reachable };
});
vi.mock('../lib/offline/hookAdapter', () => ({ isElectron: () => false, queueFirst: vi.fn(), upsertCachedRow: vi.fn(), fetchWithCache: (_t, read) => read(), readFromServer: async (_t, read) => { const r = await read(); if (r.error) throw r.error; return r.data; } }));
vi.mock('../lib/rustcore/loanShadow', () => ({ shadowLoan: () => {} }));
vi.mock('../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: 't1' }) }));
vi.mock('../context/OfflineContext', () => ({ useOffline: () => ({ online: true }) }));
vi.mock('../context/AuthContext', () => ({ useAuth: () => ({ currentUser: { roles: ['OWNER'], status: 'ACTIVE' } }) }));
const addNotification = (words) => S.said.push(words);
vi.mock('../context/NotificationContext', () => ({ useNotifications: () => ({ addNotification }) }));

let dom; let root; let act;
const all = (n, name, out = []) => { if (n.nodeName === name) out.push(n); n.childNodes?.forEach((c) => all(c, name, out)); return out; };
const props = (n) => n[Object.keys(n).find((k) => k.startsWith('__reactProps$'))];
const button = (label) => all(dom.container.ownerDocument.body, 'BUTTON').filter((b) => b.textContent.startsWith(label) || props(b)['aria-label'] === label).at(-1);
const wait = () => act(async () => { await new Promise((r) => setTimeout(r, 20)); });
const press = async (label) => { await act(async () => { props(button(label)).onClick({ preventDefault() {}, stopPropagation() {} }); }); await wait(); };
const payFrom = (id) => act(async () => { const s = all(dom.container.ownerDocument.body, 'SELECT').at(-1); props(s).onChange({ target: { value: id } }); });
const text = () => dom.container.ownerDocument.body.textContent;
const inDialog = () => text().includes('Loan payment ·');
const openDialog = () => press('Pay EMI');
const pay = () => press('Pay ₹');

beforeEach(async () => {
  Object.assign(S, { rows: [], calls: [], answer: 'ok', reachable: true, said: [], gate: null });
  vi.resetModules();
  globalThis.React = React;
  for (const m of ['error', 'warn']) vi.spyOn(console, m).mockImplementation(() => {});
  dom = installMiniDom();
  Object.defineProperty(globalThis, 'navigator', { value: { onLine: true, userAgent: 'test' }, configurable: true, writable: true });
  ({ act } = await import('react'));
  const { default: Accounts } = await import('./Accounts.jsx');
  const { createRoot } = await import('react-dom/client');
  root = createRoot(dom.container);
  await act(async () => { root.render(<Accounts />); });
  await wait();
});
afterEach(async () => { await act(async () => root.unmount()); dom.cleanup(); vi.restoreAllMocks(); });

describe('Pay EMI, the answer is lost', () => {
  it('the payment was saved, Check again: the dialog says so and closes; there is no second payment', async () => {
    await openDialog(); S.answer = 'lost'; await pay();
    expect(text()).toContain("Couldn't confirm this payment");
    S.answer = 'ok';
    await press('Check again');
    expect(inDialog()).toBe(false);
    expect(S.said).toEqual([expect.stringMatching(/^This payment was recorded: ₹1,000.* from /)]);
    expect(S.rows).toHaveLength(1);
    // Next month, in a newly opened dialog, is a new payment.
    await openDialog(); await pay();
    expect(S.rows).toHaveLength(2); expect(S.calls[1].p_key).not.toBe(S.calls[0].p_key);
  });

  it('Pay pressed before the re-read has answered: the same payment, sent again', async () => {
    await openDialog(); S.answer = 'lost'; await pay(); S.answer = 'ok';
    await act(async () => { props(button('Check again')).onClick({}); props(button('Pay ₹')).onClick({}); });
    await wait();
    expect(S.rows).toHaveLength(1); expect(new Set(S.calls.map((c) => c.p_key)).size).toBe(1); expect(inDialog()).toBe(false);
  });

  it('it was not saved: Check again leaves the dialog, and Pay pays once', async () => {
    await openDialog(); S.answer = 'dead'; await pay(); S.answer = 'ok';
    await press('Check again'); expect(inDialog()).toBe(true);
    await pay(); expect(S.rows).toHaveLength(1); expect(S.said).toEqual(['Payment recorded']);
  });

  it('closed and opened again before a re-read: still the same payment', async () => {
    await openDialog(); S.answer = 'lost'; await pay(); S.answer = 'ok';
    await press('Close'); expect(inDialog()).toBe(false);
    await openDialog(); await pay();
    expect(S.rows).toHaveLength(1);
  });

  it('another account picked for the second press: it says from which one it was paid', async () => {
    await openDialog(); await payFrom('B1'); S.answer = 'lost'; await pay();
    await payFrom('C'); S.answer = 'ok'; await pay();
    expect(S.rows.map((r) => r.account_id)).toEqual(['B1']);
    expect(S.said).toContain('This payment was already recorded from Current account. Nothing new was paid.');
  });
});

describe('Pay EMI with no internet', () => {
  it('nothing left this computer: it says not sent', async () => {
    await openDialog(); navigator.onLine = false; S.reachable = false; await pay();
    expect(S.calls).toEqual([]); expect(text()).toContain('the payment was not sent'); expect(text()).not.toContain('may have been saved');
  });
  it('an earlier try may be saved: it still says so', async () => {
    await openDialog(); S.answer = 'lost'; await pay();
    navigator.onLine = false; S.reachable = false; S.answer = 'dead'; await pay();
    expect(text()).toContain('may have been saved'); expect(text()).not.toContain('was not sent');
  });
  it('the browser is wrong about being offline: it is paid', async () => {
    await openDialog(); navigator.onLine = false; await pay();
    expect(S.rows).toHaveLength(1); expect(S.said).toEqual(['Payment recorded']);
  });
});
