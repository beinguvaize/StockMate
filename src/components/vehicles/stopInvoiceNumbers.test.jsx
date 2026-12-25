import React from 'react';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { installMiniDom } from '../../test/miniDom.js';

/** An open trip shows each stop's invoice number, never the id behind it. */
const db = { rows: [], error: null, asked: [] };
vi.mock('../../lib/supabase', () => ({
  supabase: { from: (table) => ({ select: () => ({ eq: (_c, tenant) => ({ in: async (_i, ids) => {
    db.asked.push([table, tenant, ids]);
    return db.error ? { data: null, error: db.error } : { data: db.rows.filter((r) => ids.includes(r.id)), error: null };
  } }) }) }) },
}));
vi.mock('../../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: 't1' }) }));

globalThis.React = React;
const { default: DeliveriesTab } = await import('./DeliveriesTab.jsx');

const props = {
  sub: 'ACTIVE', onSub() {}, pending: [], pastRoutes: [], vehicles: [], locations: [], balances: [], sym: '₹', driverName: () => 'Driver A',
  activeRoutes: [{ id: 'r1', status: 'ACTIVE' }],
  routeStops: [
    { id: 's1', route_id: 'r1', status: 'PENDING', client_name: 'One', invoice_id: 'INV-row-1' },
    { id: 's2', route_id: 'r1', status: 'DELIVERED', client_name: 'Two', invoice_id: 'INV-row-2' },
  ],
  deliveryInvoices: [{ id: 'INV-row-1', invoice_number: 'INV/2026-27/0001' }],
  onFail() {}, onDispatch() {}, onAddVehicle() {}, onVanSale() {}, onEndTrip() {}, onMarkStop() {},
};
let dom; let root; let act;
const text = () => dom.container.textContent;
const find = (n, pred) => (pred(n) ? n : (n.childNodes || []).reduce((hit, c) => hit || find(c, pred), null));
const open = async () => {
  const { createRoot } = await import('react-dom/client');
  root = createRoot(dom.container);
  await act(async () => { root.render(<DeliveriesTab {...props} />); });
  const button = find(dom.container, (n) => n.nodeName === 'BUTTON' && n.textContent.includes('View 2 stops'));
  await act(async () => { button[Object.keys(button).find((k) => k.startsWith('__reactProps$'))].onClick(); });
};
beforeEach(async () => {
  Object.assign(db, { rows: [{ id: 'INV-row-2', invoice_number: 'INV/2026-27/0002' }], error: null, asked: [] });
  dom = installMiniDom();
  ({ act } = await import('react'));
});
afterEach(async () => { await act(async () => root.unmount()); dom.cleanup(); vi.restoreAllMocks(); });

describe('Deliveries, the stops of a trip', () => {
  it('reads the number of a delivered stop once, and only that one', async () => {
    await open();
    expect(db.asked).toEqual([['invoices', 't1', ['INV-row-2']]]);
    expect(text()).toContain('INV/2026-27/0001');
    expect(text()).toContain('INV/2026-27/0002');
    expect(text()).not.toContain('INV-row');
  });

  it('says only "Invoice" when it cannot be read', async () => {
    vi.spyOn(console, 'warn').mockImplementation(() => {});
    db.error = { message: 'no internet' };
    await open();
    expect(text()).toContain('TwoInvoice');
    expect(text()).not.toContain('INV-row');
    expect(console.warn).toHaveBeenCalled();
  });
});
