import React, { act } from 'react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { installMiniDom } from '../../test/miniDom';

/** A line added to a saved bill, and "Duplicate as a new purchase": Save pressed again books nothing twice. */
globalThis.React = React;
const server = vi.hoisted(() => ({}));

vi.mock('../../lib/supabase', () => ({
  supabase: {
    from: () => ({
      select: () => ({ eq: (_c, id) => ({ maybeSingle: async () => ({ data: server.rows.has(id) ? { id } : null, error: null }) }) }),
      update: (v) => ({ eq: (_c, id) => ({ eq: async () => {
        if (server.noJoin) return { error: { message: 'too busy' }, count: null };
        const row = server.rows.get(id);
        if (row) Object.assign(row, v);
        return { error: null, count: row ? 1 : 0 };
      } }) }),
    }),
  },
}));
vi.mock('../../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: 't1', businessProfile: {} }) }));
vi.mock('../../context/AuthContext', () => ({ useAuth: () => ({ currentUser: { id: 'u1' }, hasPermission: () => true }) }));
vi.mock('../../context/NotificationContext', () => ({ useNotifications: () => ({ addNotification: (t) => server.said.push(t) }) }));
vi.mock('../../hooks/useAccounts', () => ({ useAccounts: () => ({ accounts: [] }), accountForMethod: () => null }));
const INWARD = { data: null, loading: false, refetch() {} };
vi.mock('../../components/reports/useGstr3bOutward', () => ({ useGstr3bInward: () => INWARD }));
vi.mock('../../lib/rustcore/purchaseShadow', () => ({ shadowPurchase() {} }));
vi.mock('./components/BillRegister', () => ({ default: (p) => { server.register = p; return null; } }));
const PRODUCTS = [{ id: 'rice', name: 'Rice', unit: 'KG', stock: 1 }, { id: 'oil', name: 'Oil', unit: 'L', stock: 1 }];
vi.mock('../../hooks/useInventory', () => ({ useInventory: () => ({ products: PRODUCTS, inventoryLocations: [], loading: false, setSellingPrice: async () => ({}) }) }));
const LISTS = { purchases: [], purchaseReturns: [], supplierPayments: [], suppliers: [{ id: 'sup', name: 'Supplier' }] };
vi.mock('../../hooks/usePurchases', () => ({ usePurchases: () => ({
  ...LISTS, loading: false, taxColumns: false, billGst: false, refetch() {}, setSupplierGstin: async () => ({}),
  add: async (p) => {
    server.calls.push(p);
    if (server.refuse?.(p)) return { error: { code: 'P0001', message: 'too much' } };
    if (server.rows.has(p.id)) return { error: { code: '23505', message: 'duplicate key value violates unique constraint "purchases_pkey"' } };
    const lost = server.lose.shift();
    if (lost !== 'before') server.rows.set(p.id, { ...p });
    return lost ? { error: { message: 'Failed to fetch' } } : { success: true };
  },
  // edit_purchase_bill: every line of the bill, and no other.
  editPurchaseBill: async ({ billId, lines }) => {
    const mine = [...server.rows.values()].filter((r) => r.bill_id === billId).map((r) => r.id).sort();
    if (mine.join() !== lines.map((l) => l.id).sort().join()) return { error: { code: 'P0001', message: 'every line of the bill' } };
    if (server.noEdit) return { error: { code: 'P0001', message: 'month closed' } };
    for (const l of lines) Object.assign(server.rows.get(l.id), { quantity: l.quantity, total_amount: l.total_amount });
    return { error: null };
  },
  payPurchase: async (p) => { server.paid.push([p.purchaseId, p.amount]); return {}; },
}) }));

const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps'))];
const all = (el, test, out = []) => { for (const c of el.childNodes || []) { if (c.nodeType === 1) { if (test(props(c) || {}, c)) out.push(c); all(c, test, out); } } return out; };
let dom; let root;
const find = (test) => all(document.body, test);
const wait = () => act(async () => { await new Promise((r) => { setTimeout(r, 15); }); });
const set = (label, value, i = 0) => act(async () => props(find((p) => p['aria-label'] === label)[i]).onChange({ target: { value } }));
const save = async () => { await act(async () => { await props(find((p) => p.onSubmit)[0]).onSubmit({ preventDefault() {} }); }); await wait(); };
const button = (word) => find((p, el) => el.nodeName === 'BUTTON' && el.textContent.includes(word))[0];
const booked = () => [...server.rows.values()].map((r) => `${r.linked_product_id} ${r.total_amount} ${r.bill_id || '-'}`).sort();
const states = () => find((p) => p['data-testid'] === 'line-state').map((e) => e.textContent);
const editing = () => find((p) => p.onSubmit).length > 0;
const LINE = { id: 'P1', bill_id: 'B1', linked_product_id: 'rice', supplier_id: 'sup', quantity: 1, total_amount: 50, payment_type: 'CASH', date: '2026-12-01' };
const add = async (id, total) => {
  await act(async () => props(button('Add another product')).onClick());
  const i = find((p) => p['aria-label'] === 'Product').length - 1;
  await set('Product', id, i); await set('Quantity', '1', i); await set('Line total', String(total), i);
};

beforeEach(async () => {
  Object.assign(server, { rows: new Map([['P1', { ...LINE }]]), calls: [], said: [], paid: [], lose: [], refuse: null, noJoin: false, noEdit: false });
  dom = installMiniDom();
  vi.spyOn(console, 'error').mockImplementation(() => {});
  const { createRoot } = await import('react-dom/client');
  const { MemoryRouter } = await import('react-router-dom');
  const { default: Page } = await import('./index.jsx');
  root = createRoot(dom.container);
  await act(async () => { root.render(<MemoryRouter initialEntries={['/purchases']}><Page /></MemoryRouter>); });
  await wait();
});
afterEach(async () => { await act(async () => root.unmount()); dom.cleanup(); vi.unstubAllGlobals(); vi.restoreAllMocks(); });

describe('a line added to a saved bill', () => {
  beforeEach(async () => {
    await act(async () => server.register.onEdit({ ...LINE, lines: [LINE] })); await wait();
  });

  it('saved at once: on the bill, once, and the form closes', async () => {
    await add('oil', 90); await save();
    expect(booked()).toEqual(['oil 90 B1', 'rice 50 B1']);
    expect(editing()).toBe(false);
  });

  it.each([['after it was saved', 'after'], ['before it was saved', 'before']])('the answer was lost %s: Save again books it once', async (_n, when) => {
    server.lose = [when];
    await add('oil', 90); await save();
    expect(states()[1]).toBe('Not confirmed. Press Save again');
    expect(find((p) => p['aria-label'] === 'Remove this new line')).toHaveLength(0);
    await save();
    expect(booked()).toEqual(['oil 90 B1', 'rice 50 B1']);
    expect(new Set(server.calls.map((c) => c.id)).size).toBe(1);
    expect(editing()).toBe(false);
  });

  it('its figure is changed after the lost answer: the bill ends with the new figure', async () => {
    server.lose = ['after'];
    await add('oil', 90); await save();
    await set('Line total', '95', 1); await save();
    expect(booked()).toEqual(['oil 95 B1', 'rice 50 B1']);
  });

  it('saved but not joined to the bill: the form stays, and Save again joins it', async () => {
    server.noJoin = true;
    await add('oil', 90); await save();
    expect(editing()).toBe(true);
    expect(states()[1]).toBe('Saved, not on this bill yet. Press Save again');
    server.noJoin = false; await save();
    expect(booked()).toEqual(['oil 90 B1', 'rice 50 B1']);
    expect(server.calls).toHaveLength(1);
  });

  it('one added line is saved, the next refused: corrected and saved again, each once', async () => {
    server.refuse = (p) => p.total_amount > 100;
    await add('oil', 90); await add('oil', 200); await save();
    expect(booked()).toEqual(['oil 90 B1', 'rice 50 B1']);
    await set('Line total', '99', 2); await save();
    expect(booked()).toEqual(['oil 90 B1', 'oil 99 B1', 'rice 50 B1']);
    expect(editing()).toBe(false);
  });

  it('refused after the lost answer, with nothing saved: a new line again, once', async () => {
    server.lose = ['before'];
    await add('oil', 90); await save();
    server.refuse = () => true; await save();
    expect(states()[1]).toBe('New line');
    server.refuse = null; await save();
    expect(booked()).toEqual(['oil 90 B1', 'rice 50 B1']);
  });

  it('money paid now goes once, to the lines as they were saved', async () => {
    await act(async () => props(button('Bills')).onClick());
    await act(async () => server.register.onEdit({ ...LINE, payment_type: 'CREDIT', lines: [{ ...LINE, payment_type: 'CREDIT' }] })); await wait();
    server.lose = ['after'];
    await add('oil', 90);
    await act(async () => props(find((p) => /^Up to/.test(p.placeholder || ''))[0]).onChange({ target: { value: '70' } }));
    await save();
    expect(server.paid).toEqual([]);
    await save();
    expect(server.paid).toEqual([['P1', 50], [server.calls[0].id, 20]]);
  });

  it('settled, and then the bill itself is refused: Save again books nothing twice', async () => {
    server.lose = ['after'];
    await add('oil', 90); await save();
    server.noEdit = true; await save();
    server.noEdit = false; await save();
    expect(booked()).toEqual(['oil 90 B1', 'rice 50 B1']);
  });
});

describe('Duplicate as a new purchase', () => {
  const total = () => server.rows.size - 1;
  beforeEach(async () => { await act(async () => server.register.onDuplicate(LINE)); await wait(); });

  it.each([['after it was saved', 'after'], ['before it was saved', 'before']])('the answer was lost %s: Save again books it once', async (_n, when) => {
    server.lose = [when];
    await save();
    expect(server.said.at(-1)).toContain('may have been saved');
    expect(button('Save again')).toBeTruthy();
    await save();
    expect(total()).toBe(1);
    expect(new Set(server.calls.map((c) => c.id)).size).toBe(1);
    expect(server.said.at(-1)).toBe('Purchase duplicated');
  });

  it('refused: the form is open for a correction, and the next try is a new one', async () => {
    server.refuse = () => true; await save();
    expect(server.said.at(-1)).toContain('too much');
    expect(button('Save again')).toBeFalsy();
    server.refuse = null; await save();
    expect(total()).toBe(1);
  });

  it('opened again on purpose: a second purchase', async () => {
    await save();
    await act(async () => server.register.onDuplicate(LINE)); await wait(); await save();
    expect(total()).toBe(2);
  });
});
