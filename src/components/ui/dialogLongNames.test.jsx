import React, { act } from 'react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { installMiniDom } from '../../test/miniDom';

/**
 * A name without a space breaks inside its dialog, also where the dialog draws its own
 * header: every place that holds the name has a break-words card around it, and nothing
 * beside it in a row keeps its full width.
 */
globalThis.React = React;
vi.mock('../../lib/supabase', () => ({ supabase: {}, restInsert: vi.fn(), restUpdate: vi.fn(), restRpc: vi.fn() }));

const NAME = 'SRIVENKATESWARAENTERPRISESANDGENERALTRADINGCOMPANYPRIVATELIMITED';
const no = () => {};
const client = { id: 'c', name: NAME, outstanding_balance: 0 };
const order = { id: 'o', order_number: 'ORD-1', client_name: NAME, grand_total: 100, items: [{}], status: 'DELIVERED' };
const estimate = { id: 'e', estimate_number: 'EST-1', client_name: NAME, grand_total: 100, items: [] };
const vehicle = { id: 'v', name: NAME, plate: 'KL 1' };
// with "You owe <name> after", which is there only when what is owed is known
const purchase = (line) => ({
  target: { bill: { id: 'b1', bill_no: 'INV 1', supplier_name: NAME, date: '2026-12-20', lines: [{ id: 'l1' }] }, line }, cur: '₹', productName: () => NAME,
  facts: { wholeBill: !line, credit: true, total: 100, products: 1, pieces: 2, before: 300, after: 200, owedDrop: 100, cashBack: 0 },
});
const from = (load, name, props) => async () => { const m = await load(); const C = m[name]; return <C onClose={no} {...props} />; };

const DIALOGS = [
  ['Delete client', from(() => import('../clients/DeleteClientDialog'), 'default', { client })],
  ['client cannot be deleted yet', from(() => import('../clients/DeleteClientDialog'), 'default', { client: { ...client, outstanding_balance: 5 } })],
  ['already in your clients', from(() => import('../clients/DuplicateClientDialog'), 'default', { matches: [{ client, sameName: true }] })],
  ['Delete payment', from(() => import('../clients/DeletePaymentDialog'), 'default', { target: { id: 'p', amount: 1, date: '2026-12-20', method: 'CASH' }, clientName: NAME })],
  ['Edit payment', from(() => import('../clients/EditPaymentDialog'), 'default', { target: { id: 'p', amount: 1, date: '2026-12-20', method: 'CASH' }, clientName: NAME, balance: 10 })],
  ['Delete purchase bill', from(() => import('../suppliers/DeletePurchaseDialog'), 'DeletePurchaseView', purchase(null))],
  ['Delete one line of a purchase bill', from(() => import('../suppliers/DeletePurchaseDialog'), 'DeletePurchaseView', purchase({ id: 'l1' }))],
  ['Delete bill', from(() => import('../sales/DeleteBillDialog'), 'default', { sale: { id: 's1', date: '2026-12-20', totalAmount: 1, paymentMethod: 'CREDIT', items: [{}] }, clientName: NAME })],
  ['Delete refund', from(() => import('../refunds/DeleteRefundDialog'), 'default', { refund: { id: 'r', amount: 1, method: 'CASH', date: '2026-12-20', client_id: 'c' }, clientName: NAME })],
  ['Convert order', from(() => import('../orders/OrderDialogs'), 'ConvertOrderDialog', { order })],
  ['Delete order', from(() => import('../orders/OrderDialogs'), 'DeleteOrderDialog', { order })],
  ['Convert estimate', from(() => import('../estimates/EstimateDialogs'), 'ConvertDialog', { estimate })],
  ['Delete estimate', from(() => import('../estimates/EstimateDialogs'), 'DeleteEstimateDialog', { estimate })],
  ['Delete vehicle', from(() => import('../vehicles/VehicleDialogs'), 'DeleteVehicleDialog', { vehicle, units: 0 })],
  ['Manufacturing', from(() => import('../manufacturing/MfgDialog'), 'default', { open: true, title: NAME, subtitle: NAME })],
  ['Delete supplier', from(() => import('../suppliers/parts'), 'HoldConfirmDialog', { open: true, title: `Delete ${NAME}?`, holdLabel: 'Hold' })],
  ['Payroll confirm', from(() => import('../payroll/ConfirmDialog'), 'default', { open: true, title: `Remove ${NAME}?`, confirmLabel: 'Remove' })],
  ['Options at the till', from(() => import('../../pages/sales/components/pos/ModifierSheet'), 'default', { product: { id: 'p', name: NAME, sellingPrice: 1 }, onCancel: no, formatCurrency: String })],
  ['Is this price right?', from(() => import('../../pages/purchases/components/PriceCheckDialog'), 'default', { flagged: [{ key: 'k', name: NAME, newCost: 2, lastCost: 1, lastDate: '2026-12-01', pct: 100, direction: 'up' }], onChange: no })],
];

const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps'))] || {};
const cls = (el) => String(props(el).className || '').split(/\s+/);
const all = (el, test, out = []) => { for (const c of el.childNodes || []) { if (c.nodeType === 1) { if (test(c)) out.push(c); all(c, test, out); } } return out; };
let dom; let root;
beforeEach(() => { dom = installMiniDom(); globalThis.IS_REACT_ACT_ENVIRONMENT = true; root = null; });
afterEach(async () => { if (root) await act(async () => root.unmount()); dom.cleanup(); });

describe('a long name stays inside its dialog', () => {
  it.each(DIALOGS)('%s', async (_n, make) => {
    const { createRoot } = await import('react-dom/client');
    const node = await make();
    root = createRoot(dom.container);
    await act(async () => root.render(node));
    const has = (el) => el.textContent.includes(NAME);
    const where = all(document.body, (el) => has(el) && !all(el, has).length);
    expect(where.length).toBeGreaterThan(0);
    for (const el of where) {
      const up = []; for (let e = el; e && e !== document.body; e = e.parentNode) up.push(e);
      expect(up.some((e) => cls(e).includes('break-words') || cls(e).includes('truncate'))).toBe(true);
      // in a row the box with the name may get narrower than the name
      for (const e of up) {
        if (e.parentNode === document.body || cls(e).includes('m-dialog') || cls(e.parentNode).includes('flex-col')) continue;
        if (cls(e.parentNode).includes('flex')) expect(cls(e)).toContain('min-w-0');
      }
    }
  });
});
