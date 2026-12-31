import React, { act } from 'react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { installMiniDom } from '../../test/miniDom';

/** Edit bill, a credit bill: "Already paid" and "Still due" are the bill's own, and all of what is due can be paid. */
globalThis.React = React;
const S = vi.hoisted(() => ({}));
vi.mock('../../lib/supabase', () => ({ supabase: { from: () => ({
  select: () => ({ in: async (_c, ids) => { if (S.down) throw new TypeError('Failed to fetch'); return { data: ids.filter((id) => S.rows.has(id)).map((id) => { const { paid_amount, payment_type } = S.rows.get(id); return { id, paid_amount, payment_type }; }), error: null }; }, eq: (_c, id) => ({ maybeSingle: async () => ({ data: S.rows.has(id) ? { id } : null, error: null }) }) }),
  update: (v) => ({ eq: (_c, id) => ({ eq: async () => {
    if (S.noJoin) return { error: { message: 'too busy' }, count: null };
    Object.assign(S.rows.get(id), v);
    return { error: null, count: 1 };
  } }) }),
}) } }));
vi.mock('../../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: 't1', businessProfile: {} }) }));
vi.mock('../../context/AuthContext', () => ({ useAuth: () => ({ currentUser: { id: 'u1' }, hasPermission: () => true }) }));
vi.mock('../../context/NotificationContext', () => ({ useNotifications: () => ({ addNotification: (t) => S.said.push(t) }) }));
vi.mock('../../hooks/useAccounts', () => ({ useAccounts: () => ({ accounts: [] }), accountForMethod: () => null }));
const INWARD = { data: null, loading: false, refetch() {} };
vi.mock('../../components/reports/useGstr3bOutward', () => ({ useGstr3bInward: () => INWARD }));
vi.mock('../../lib/rustcore/purchaseShadow', () => ({ shadowPurchase() {} }));
vi.mock('./components/BillRegister', () => ({ default: (p) => { S.register = p; return null; } }));
const PRODUCTS = [{ id: 'rice', name: 'Rice', unit: 'KG', stock: 1 }, { id: 'oil', name: 'Oil', unit: 'L', stock: 1 }];
vi.mock('../../hooks/useInventory', () => ({ useInventory: () => ({ products: PRODUCTS, inventoryLocations: [], loading: false, setSellingPrice: async () => ({}) }) }));
const NONE = []; const SUPPLIERS = [{ id: 'sup', name: 'Supplier' }];
const isCredit = (t) => ['CREDIT', 'UDHAAR', 'POST-CAPITAL'].includes(t);
vi.mock('../../hooks/usePurchases', () => ({ usePurchases: () => { [, S.redraw] = React.useReducer((x) => x + 1, 0); return ({
  waitingPayments: S.waits, purchases: S.list, purchaseReturns: NONE, supplierPayments: S.payments, suppliers: SUPPLIERS,
  loading: false, taxColumns: false, billGst: false, refetch() {}, setSupplierGstin: async () => ({}),
  add: async (p) => { S.rows.set(p.id, { ...p, paid_amount: 0 }); return { success: true }; },
  editPurchaseBill: async ({ lines, paymentType }) => {
    for (const l of lines) {
      const row = S.rows.get(l.id);
      if (!isCredit(row.payment_type) && isCredit(paymentType)) row.paid_amount = 0;   // the server's rule
      Object.assign(row, { total_amount: l.total_amount, payment_type: paymentType });
    }
    return { error: null };
  },
  // the server's rule: never more than the line owes
  payPurchase: async (p) => {
    const row = S.rows.get(p.purchaseId);
    if (p.amount > row.total_amount - row.paid_amount + 0.005) return { error: { code: 'P0001', message: 'more than is due' } };
    row.paid_amount += p.amount; S.sent.push(p.amount);
    return {};
  },
}); } }));

const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps'))];
const find = (test, el = document.body, out = []) => { for (const c of el.childNodes || []) { if (c.nodeType === 1) { if (test(props(c) || {}, c)) out.push(c); find(test, c, out); } } return out; };
const wait = () => act(async () => { await new Promise((r) => { setTimeout(r, 15); }); });
const set = (label, value, i = 0) => act(async () => props(find((p) => p['aria-label'] === label)[i]).onChange({ target: { value } }));
const figure = (word) => find((_p, el) => el.nodeName === 'SPAN' && el.textContent === word)[0].parentNode.textContent.slice(word.length);
const figures = () => [figure('Already paid'), figure('Still due')];
const payBox = () => find((p) => /^(Up to|Nothing left)/.test(p.placeholder || ''))[0];
const save = async () => { await act(async () => { await props(find((p) => p.onSubmit)[0]).onSubmit({ preventDefault() {} }); }); await wait(); };
const addOil = async (total) => {
  await act(async () => props(find((_p, el) => el.nodeName === 'BUTTON' && el.textContent.includes('Add another product'))[0]).onClick());
  const i = find((p) => p['aria-label'] === 'Product').length - 1;
  await set('Product', 'oil', i); await set('Quantity', '1', i); await set('Line total', total, i);
};
const line = (id, total, paid) => ({ id, bill_id: 'B1', linked_product_id: 'rice', supplier_id: 'sup', quantity: 1, total_amount: total, paid_amount: paid, payment_type: 'CREDIT', date: '2026-12-01' });
const later = (id, amount) => ({ id: `SUPP-${id}-${amount}`, purchase_id: id, supplier_id: 'sup', amount, date: '2026-12-05', deleted_at: null });

let dom; let root;
/** lines: the bill as saved; payments: the payment rows, which never include the money given at entry. */
const open = async (lines, payments = []) => {
  S.rows = new Map(lines.map((l) => [l.id, { ...l }])); S.payments = payments;
  const { createRoot } = await import('react-dom/client');
  const { MemoryRouter } = await import('react-router-dom');
  const { default: Page } = await import('./index.jsx');
  root = createRoot(dom.container);
  await act(async () => { root.render(<MemoryRouter initialEntries={['/purchases']}><Page /></MemoryRouter>); });
  await wait();
  await act(async () => S.register.onEdit({ ...lines[0], lines })); await wait();
};
/** Pays the whole of what the form says is due: all of it must be placed, and the bill be paid up. */
const payAll = async (due) => {
  expect(props(payBox()).placeholder).toBe(`Up to ₹${due}`);
  await act(async () => props(payBox()).onChange({ target: { value: due } }));
  await save();
  expect(S.sent.reduce((t, x) => t + x, 0)).toBe(Number(due));
  expect(S.said.filter((t) => /^Only |refused|could not/i.test(t))).toEqual([]);
  expect([...S.rows.values()].every((r) => r.paid_amount === r.total_amount)).toBe(true);
};
beforeEach(() => { Object.assign(S, { said: [], sent: [], noJoin: false, down: false, list: NONE, waits: NONE }); dom = installMiniDom(); vi.spyOn(console, 'error').mockImplementation(() => {}); });
afterEach(async () => { await act(async () => root.unmount()); dom.cleanup(); vi.restoreAllMocks(); });

describe('Edit bill: what is paid and what is due', () => {
  it('paid at entry', async () => {
    await open([line('P1', 500, 200)]);
    expect(figures()).toEqual(['₹200.00', '₹300.00']);
    await payAll('300.00');
  });

  it('part paid later, with a payment', async () => {
    await open([line('P1', 500, 150)], [later('P1', 150)]);
    expect(figures()).toEqual(['₹150.00', '₹350.00']);
    await payAll('350.00');
  });

  it('paid in two parts: at entry and later, over two lines', async () => {
    await open([line('P1', 300, 300), line('P2', 200, 50)], [later('P1', 100), later('P2', 50)]);
    expect(figures()).toEqual(['₹350.00', '₹150.00']);
    await payAll('150.00');
  });

  const waits = (state, amount) => [{ id: 'W', state, whole: false, supplierId: 'sup', purchaseId: 'P1', amount, method: 'CASH', date: '2026-12-05', reason: 'Bill is locked' }];
  it('a payment from this computer that waits to be sent is off what is due, and off what is paid now', async () => {
    S.waits = waits('waiting', 300); S.list = [line('P1', 300, 0), line('P2', 200, 0)];
    await open(S.list);
    expect(figures()).toEqual(['₹0.00', '₹200.00']); expect(figure('Covered by a waiting payment')).toBe('₹300.00');
    expect(props(payBox()).placeholder).toBe('Up to ₹200.00');
    await act(async () => props(payBox()).onChange({ target: { value: '200.00' } })); await save();
    expect(S.sent).toEqual([200]); expect(S.rows.get('P1').paid_amount).toBe(0); expect(S.rows.get('P2').paid_amount).toBe(200);
  });

  it('a refused payment in the queue: said, and nothing can be paid now', async () => {
    S.waits = waits('refused', 300); S.list = [line('P1', 300, 0)];
    await open(S.list);
    expect(figures()).toEqual(['₹0.00', '₹300.00']); expect(props(payBox()).disabled).toBe(true);
    expect(document.body.textContent).toMatch(/Paying waits: the payment of ₹300\.00 to .*Bill is locked/);
  });

  it('paid in full at entry: nothing left to pay', async () => {
    await open([line('P1', 500, 500)]);
    expect(figures()).toEqual(['₹500.00', '₹0.00']);
    expect(props(payBox()).disabled).toBe(true);
  });

  it('a line added by an earlier Save that did not finish counts as unpaid', async () => {
    await open([line('P1', 500, 200)]);
    await addOil('90');
    expect(figures()).toEqual(['₹200.00', '₹390.00']);
    S.noJoin = true; await save();
    expect(S.rows.size).toBe(2);
    expect(figures()).toEqual(['₹200.00', '₹390.00']);
    S.noJoin = false;
    await payAll('390.00');
  });

  it('a total typed now moves what is due, not what is paid', async () => {
    await open([line('P1', 500, 200)]);
    await set('Line total', '450');
    expect(figures()).toEqual(['₹200.00', '₹250.00']);
    await payAll('250.00');
  });

  it('a line lowered below what was paid on it does not pay for another line', async () => {
    await open([line('P1', 300, 300), line('P2', 200, 0)]);
    await set('Line total', '250');
    expect(figures()).toEqual(['₹300.00', '₹200.00']);
  });

  it('nothing paid', async () => {
    await open([line('P1', 500, 0)]);
    expect(figures()).toEqual(['₹0.00', '₹500.00']);
    await payAll('500.00');
  });

  // On that change the server starts the bill unpaid.
  it.each([['paid in full', 500], ['part paid', 200]])('a cash bill, %s, changed to credit: the whole bill is due, and can be paid', async (_n, paid) => {
    await open([{ ...line('P1', 500, paid), payment_type: 'CASH' }]);
    await act(async () => props(find((p) => p.id === 'be-paytype')[0]).onChange({ target: { value: 'CREDIT' } }));
    expect(figures()).toEqual(['₹0.00', '₹500.00']);
    await payAll('500.00');
  });

  it('a cash bill made Credit, a line added but not joined: the next Save still pays, and is not refused for what "was" paid', async () => {
    await open([{ ...line('P1', 500, 500), payment_type: 'CASH' }]);
    await act(async () => props(find((p) => p.id === 'be-paytype')[0]).onChange({ target: { value: 'CREDIT' } }));
    await addOil('90');
    await act(async () => props(payBox()).onChange({ target: { value: '590.00' } }));
    S.noJoin = true; await save(); S.noJoin = false;
    expect(S.sent).toEqual([]); expect(S.said.join()).not.toMatch(/is paid on this bill now/);
    await payAll('590.00');
  });

  it('another device pays after the amount was typed: nothing is saved before the person was told, and then it is', async () => {
    await open([line('P1', 500, 100)]);
    await act(async () => props(payBox()).onChange({ target: { value: '30' } }));
    S.rows.get('P1').paid_amount = 150;
    await save();
    expect(S.said).toEqual([expect.stringMatching(/^Nothing was saved: ₹150\.00 is paid on this bill now\. It was ₹100\.00/)]);
    expect(S.sent).toEqual([]);
    await save(); expect(S.sent).toEqual([30]);
  });

  it('the server cannot be asked first: Save goes on as before', async () => {
    await open([line('P1', 500, 200)]); S.down = true;
    await payAll('300.00');
  });

  it('another device pays while the form is open: once the list is read again, the form says so and pays the rest', async () => {
    await open([line('P1', 300, 0), line('P2', 200, 0)]);
    expect(figures()).toEqual(['₹0.00', '₹500.00']);
    S.rows.get('P1').paid_amount = 200;
    S.list = [...S.rows.values()].map((r) => ({ ...r }));
    await act(async () => S.redraw());
    expect(figures()).toEqual(['₹200.00', '₹300.00']);
    await payAll('300.00');
  });
});
