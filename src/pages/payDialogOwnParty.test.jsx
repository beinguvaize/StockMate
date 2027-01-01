import React, { act } from 'react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { installMiniDom } from '../test/miniDom';
import { pinClock } from '../test/pinClock.js';

// The rows below are dated December 2026; the ledger opens on "this month".
pinClock();

/**
 * A pay dialog belongs to the supplier it was opened for. The header search goes from one
 * supplier's ledger straight to another's, and the browser's Back returns the same way:
 * the page component stays, only the supplier in the address changes. The real page,
 * dialog and usePurchases; the server is a stand-in that keeps what it was sent.
 */
globalThis.React = React;
const S = vi.hoisted(() => ({}));
const rowsOf = {
  suppliers: () => [{ id: 'sup', tenant_id: 't1', name: 'First Traders', balance: 0 }, { id: 'sup2', tenant_id: 't1', name: 'Second Traders', balance: 0 }],
  purchases: () => ['sup', 'sup2'].map((sup, i) => ({ id: `B${i + 1}`, bill_id: `B${i + 1}`, bill_no: `N-${i + 1}`, tenant_id: 't1', supplier_id: sup, supplier_name: i ? 'Second Traders' : 'First Traders', date: '2026-12-20', created_at: '2026-12-20T10:00:00Z', payment_type: 'CREDIT', total_amount: 500, paid_amount: 0, quantity: 1 })),
  supplier_payments: () => [{ id: 'SUPP-A1X', tenant_id: 't1', supplier_id: 'sup2', supplier_name: 'Second Traders', purchase_id: null, amount: 70, date: '2026-12-21', created_at: '2026-12-21T10:00:00Z', payment_method: 'CASH' }],
};
vi.mock('../lib/supabase', () => {
  const from = (table) => {
    let one = false;
    const chain = new Proxy(() => chain, { get: (_t, k) => {
      if (k === 'then') return (ok, no) => Promise.resolve({ data: one ? null : rowsOf[table]?.() || [], error: null }).then(ok, no);
      if (k === 'maybeSingle') return () => { one = true; return chain; };
      return () => chain;
    } });
    return chain;
  };
  const channel = () => { const c = { on: () => c, subscribe: () => c }; return c; };
  return {
    supabase: { from, channel, removeChannel() {}, rpc: async () => ({ data: null, error: null }) }, restInsert: vi.fn(), restUpdate: vi.fn(),
    restRpc: async (fn, p) => {
      if (!/settle_/.test(fn)) return { data: null, error: null };
      S.sent.push({ fn, ...p });
      return S.answer ? S.answer : { data: null, error: null };
    },
  };
});
vi.mock('../lib/offline/mode.js', async (o) => ({ ...(await o()), localFirstEnabled: () => false, outboxEnabled: () => false }));
vi.mock('../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: 't1', businessProfile: {} }) }));
vi.mock('../context/AuthContext', () => ({ useAuth: () => ({ currentUser: { id: 'u1' }, hasPermission: () => true }) }));
vi.mock('../hooks/useAccounts', () => ({ useAccounts: () => ({ accounts: [] }), accountForMethod: () => null }));
vi.mock('../lib/realtime', () => ({ realtimeEnabled: () => false }));
vi.mock('../hooks/useRefetchOnFocus', () => ({ default: () => {} }));

const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps'))] || {};
const find = (test, el = document.body, out = []) => { for (const c of el.childNodes || []) { if (c.nodeType === 1) { if (test(props(c), c)) out.push(c); find(test, c, out); } } return out; };
let dom; let root;
const button = (re) => find((_p, el) => el.nodeName === 'BUTTON' && re.test(el.textContent)).at(-1);
const wait = async (ms = 60) => { const end = Date.now() + ms; while (Date.now() < end) await act(async () => { await new Promise((r) => { setTimeout(r, 4); }); }); };
const press = (re) => act(async () => { await props(button(re)).onClick({ stopPropagation() {}, preventDefault() {} }); });
const box = () => find((p) => p.id === 'pay-amount')[0];
const type = (v) => act(async () => props(box()).onChange({ target: { value: v } }));
const text = () => document.body.textContent;
const go = async (to) => { await act(async () => S.go(to)); await wait(); };

beforeEach(async () => {
  Object.assign(S, { sent: [], answer: null, notices: [] });
  dom = installMiniDom(); globalThis.IS_REACT_ACT_ENVIRONMENT = true;
  vi.spyOn(console, 'error').mockImplementation(() => {}); vi.spyOn(console, 'warn').mockImplementation(() => {});
  const { createRoot } = await import('react-dom/client');
  const { MemoryRouter, Routes, Route, useNavigate } = await import('react-router-dom');
  const { NotificationProvider, useNotifications } = await import('../context/NotificationContext');
  const { default: Ledger } = await import('./SupplierLedger.jsx');
  const Outside = () => { S.go = useNavigate(); S.notices = useNotifications().notifications.map((n) => n.message); return null; };
  root = createRoot(dom.container);
  await act(async () => { root.render(<MemoryRouter initialEntries={['/suppliers/ledger/sup2']}><NotificationProvider><Outside />
    <Routes><Route path="/suppliers/ledger/:id" element={<Ledger />} /></Routes></NotificationProvider></MemoryRouter>); });
  await wait(100);
  await go('/suppliers/ledger/sup');   // as the header search does
  expect(text()).toMatch(/First Traders/);
});
afterEach(async () => { await act(async () => root.unmount()); await new Promise((r) => { setTimeout(r, 60); }); dom.cleanup(); vi.restoreAllMocks(); });

describe('a pay dialog open on one supplier, then Back to another supplier\'s ledger', () => {
  it.each([['the whole supplier', /^Record payment/], ['one bill line', /^Pay$/]])('%s: nothing typed is sent for the other supplier', async (_n, openIt) => {
    await press(openIt); await type('200');
    await go(-1);
    expect(text()).toMatch(/Second Traders/);
    if (button(/^Pay ₹200/)) { await press(/^Pay ₹200/); await wait(); }
    expect(S.sent).toEqual([]);
    expect(box()).toBeFalsy();
  });

  it('opened again there, it starts empty and pays the supplier on the page', async () => {
    await press(/^Record payment/); await type('200');
    await go(-1);
    await press(/^Record payment/);
    expect(props(box()).value).toBe('');
    await type('30'); await press(/^Pay ₹30/); await wait();
    expect(S.sent).toEqual([expect.objectContaining({ p_supplier_id: 'sup2', p_amount: 30 })]);
  });

  it.each([
    ['refused', { data: null, error: { code: 'P0001', status: 400, message: 'the day is closed' } }, /First Traders.*the day is closed/],
    ['without an answer', { data: null, error: new TypeError('Failed to fetch') }, /First Traders.*may have been saved. Check the ledger before paying again/],
  ])('already sent for the first supplier and then %s: said, with the supplier\'s name', async (_n, answer, words) => {
    let come; S.answer = new Promise((r) => { come = () => r(answer); });
    await press(/^Record payment/); await type('200');
    act(() => { props(button(/^Pay ₹200/)).onClick(); }); await wait();
    expect(S.sent).toEqual([expect.objectContaining({ p_supplier_id: 'sup', p_amount: 200 })]);
    await go(-1);
    await act(async () => come()); await wait();
    expect(S.notices.join('|')).toMatch(words);
    expect(box()).toBeFalsy();
  });
});
