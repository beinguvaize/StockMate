import React, { act } from 'react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { installMiniDom } from '../test/miniDom';

/**
 * The search box of a supplier's ledger: a bill entered in several lines can hold more
 * than one bill number, and is found by any of them. The real page; only its lists are given.
 */
globalThis.React = React;
const S = vi.hoisted(() => {
  const line = (id, bill, date, minute, over) => ({
    id, bill_id: bill, tenant_id: 't1', supplier_id: 'sup', supplier_name: 'Supplier', date, created_at: `${date}T10:0${minute}:00Z`,
    payment_type: 'CREDIT', total_amount: 100, paid_amount: 0, deleted_at: null, ...over,
  });
  const buys = {
    purchases: [
      line('e1', 'E', '2026-10-20', 0, { bill_no: 'INV 1', linked_product_id: 'fp', total_amount: 40 }),
      line('e2', 'E', '2026-10-20', 1, { bill_no: 'INV 2', linked_product_id: 'cv', total_amount: 60.5 }),
      line('f1', 'F', '2026-10-21', 0, { linked_product_id: 'fp', total_amount: 10 }),
      line('f2', 'F', '2026-10-21', 1, { bill_no: 'INV 3', notes: 'torn box', total_amount: 5 }),
    ],
    purchaseReturns: [],
    supplierPayments: [{ id: 'pay-9', supplier_id: 'sup', supplier_name: 'Supplier', amount: 7, date: '2026-10-22', created_at: '2026-10-22T10:00:00Z', payment_method: 'CASH', reference_no: 'UTR 77', purchase_id: null, deleted_at: null }],
    loading: false, refetch: async () => {},
  };
  return { buys, people: { suppliers: [{ id: 'sup', name: 'Supplier' }], loading: false }, stock: { products: [{ id: 'fp', name: 'Plate' }, { id: 'cv', name: 'Cover' }], loading: false } };
});
vi.mock('../lib/supabase', () => {
  const chain = new Proxy(() => chain, { get: (_t, k) => (k === 'then' ? (ok) => Promise.resolve({ data: [], error: null }).then(ok) : () => chain) });
  return { supabase: { from: () => chain, rpc: async () => ({ data: null, error: null }) }, restInsert: vi.fn(), restUpdate: vi.fn(), restRpc: async () => ({ data: null, error: null }) };
});
vi.mock('../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: 't1', businessProfile: {} }) }));
vi.mock('../context/AuthContext', () => ({ useAuth: () => ({ currentUser: { id: 'u1' }, hasPermission: () => true }) }));
vi.mock('../context/NotificationContext', () => ({ useNotifications: () => ({ addNotification() {}, removeNotification() {} }) }));
vi.mock('../hooks/usePeople', () => ({ usePeople: () => S.people }));
vi.mock('../hooks/usePurchases', () => ({ usePurchases: () => S.buys }));
vi.mock('../hooks/useInventory', () => ({ useInventory: () => S.stock }));
vi.mock('../hooks/useSupplierBillsAnswer', () => ({ default: () => 'answered' }));
vi.mock('../hooks/useWaitingPurchases', () => ({ useWaitingPurchases: () => [] }));

const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps'))] || {};
const all = (el, test, out = []) => { for (const c of el.childNodes || []) { if (c.nodeType === 1) { if (test(props(c), c)) out.push(c); all(c, test, out); } } return out; };
const find = (test) => all(document.body, test);
let dom; let root;
/** What the ledger lists for these words: each row's text. */
const found = async (words) => {
  await act(async () => props(find((p) => p['aria-label'] === 'Search the ledger')[0]).onChange({ target: { value: words } }));
  const body = find((_p, el) => el.nodeName === 'TBODY')[0];
  return body.childNodes.map((tr) => tr.textContent);
};
const E = expect.stringMatching(/INV 1.*2 items.*100\.50/); const F = expect.stringMatching(/2 items.*15\.00/);
const NOTHING = [expect.stringContaining('Nothing matches this filter')];

beforeEach(async () => {
  dom = installMiniDom();
  const { createRoot } = await import('react-dom/client');
  const { MemoryRouter, Routes, Route } = await import('react-router-dom');
  const { default: Ledger } = await import('./SupplierLedger.jsx');
  root = createRoot(dom.container);
  await act(async () => { root.render(<MemoryRouter initialEntries={['/suppliers/ledger/sup']}><Routes><Route path="/suppliers/ledger/:id" element={<Ledger />} /></Routes></MemoryRouter>); });
  // The page opens on this month: show every period.
  await act(async () => props(find((_p, el) => el.nodeName === 'BUTTON' && el.textContent.trim() === 'All')[0]).onClick({}));
});
afterEach(async () => { await act(async () => root.unmount()); dom.cleanup(); });

describe('the search of a supplier\'s ledger', () => {
  it('finds a bill by the number on any of its lines, once, whole and with its total', async () => {
    expect(await found('INV 1')).toEqual([E]);
    expect(await found(' inv 2 ')).toEqual([E]);
    expect(await found('inv 3')).toEqual([F]);   // its first line has no number
    expect(await found('inv')).toEqual([E, F]);
    expect(await found('inv 4')).toEqual(NOTHING);
  });
  it('and shows that number: "+1 more" on the bill, each line\'s own once it is opened', async () => {
    const [row] = await found('inv 2');
    expect(row).toContain('INV 1 +1 more');
    const body = find((_p, el) => el.nodeName === 'TBODY')[0];
    await act(async () => props(body.childNodes[0]).onClick({ target: { closest: () => null }, stopPropagation() {}, preventDefault() {} }));
    const lines = find((_p, el) => el.nodeName === 'TBODY')[0].childNodes.slice(1).map((tr) => tr.textContent);
    expect(lines).toEqual([expect.stringMatching(/^Plate.*Bill no\. INV 1/), expect.stringMatching(/^Cover.*Bill no\. INV 2/)]);
    const [f] = await found('inv 3');   // its first line has no number
    expect(f).toContain('INV 3');
    expect(f).not.toContain('more');
  });
  it('and a long number breaks inside the table, on the bill and on its opened lines', async () => {
    await found('inv 2');
    const body = () => find((_p, el) => el.nodeName === 'TBODY')[0];
    await act(async () => props(body().childNodes[0]).onClick({ target: { closest: () => null }, stopPropagation() {}, preventDefault() {} }));
    for (const text of ['INV 1 +1 more', 'INV 1', 'INV 2']) {
      const [el, ...rest] = all(body(), (p, x) => x.nodeName === 'SPAN' && x.textContent === text);
      expect([text, rest.length, props(el || {}).className]).toEqual([text, 0, expect.stringMatching(/\binline-block\b.*\bmax-w-\S+ .*\bbreak-words\b/)]);
    }
  });
  it('a number with more than 20 characters in a row lets its column get narrow, a shorter one does not', async () => {
    const bill = S.buys.purchases[2]; const LONG = 'INV202627000000000001';
    try {
      for (const [no, narrow] of [[LONG, true], [LONG.slice(0, 20), false], ['INV/2026-27/00001 to INV/2026-27/00009', false]]) {
        bill.bill_no = no;
        await found(no);
        const [el] = find((p, x) => x.nodeName === 'SPAN' && x.textContent.startsWith(no) && /max-w-/.test(p.className || ''));
        expect([no, /\bmin-w-\[120px\] wrap-anywhere\b/.test(props(el).className), /\bbreak-words\b/.test(props(el).className)]).toEqual([no, narrow, !narrow]);
      }
    } finally { delete bill.bill_no; }
  });
  it('and as before by product, note and a payment\'s reference', async () => {
    expect(await found('cover')).toEqual([E]);
    expect(await found('torn')).toEqual([F]);
    expect(await found('utr 77')).toHaveLength(1);
    expect(await found('')).toHaveLength(3);
  });
});
