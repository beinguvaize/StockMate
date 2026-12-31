import React from 'react';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { installMiniDom } from '../test/miniDom.js';

/**
 * The Vehicles page with its own reads: which warehouse a van load shows, and a
 * van sale that is not opened when the van's stock could not be read.
 */
const state = {};
const said = [];
const went = [];
const seen = {};
const orders = [];
let reply;   // table -> what the read answers
const query = (table) => {
  const q = { select: () => q, is: () => q, eq: () => q, gt: () => q, order: (k) => { orders.push(`${table}.${k}`); return q; }, limit: () => q, maybeSingle: () => q, then: (ok) => Promise.resolve(reply(table)).then(ok) };
  return q;
};
vi.mock('../lib/supabase', () => ({ supabase: { from: (t) => query(t) }, restRpc: async () => ({}) }));
vi.mock('react-router-dom', () => ({ useNavigate: () => (...a) => went.push(a) }));
vi.mock('../context/AuthContext', () => ({ useAuth: () => ({ hasPermission: () => true, hasRole: () => true }) }));
vi.mock('../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: 't1', businessProfile: {} }) }));
vi.mock('../context/NotificationContext', () => ({ useNotifications: () => ({ addNotification: (m) => said.push(m) }) }));
vi.mock('../hooks/useOperations', () => ({ useOperations: () => state.ops }));
vi.mock('../hooks/useInventory', () => ({ useInventory: () => state.inv }));
vi.mock('../hooks/usePeople', () => ({ usePeople: () => ({ employees: [], clients: [] }) }));
vi.mock('../components/ui/Tabs', () => ({ Tabs: (p) => { seen.tab = p.onChange; return null; } }));
vi.mock('../components/vehicles/DeliveriesTab', () => ({ default: (p) => { seen.vanSale = p.onVanSale; return null; } }));
vi.mock('../components/vehicles/StockTab', () => ({ default: (p) => { seen.load = p.onLoad; seen.unload = p.onUnload; return null; } }));
vi.mock('../components/VanLoadBuilder', () => ({ default: (p) => { seen.builder = p; return null; } }));

globalThis.React = React;
const { default: Vehicles } = await import('./Vehicles.jsx');

const van = { id: 'v1', name: 'Van 1' };
const route = { id: 'r1', status: 'ACTIVE', vehicleId: 'v1' };
let dom; let root; let act;

beforeEach(async () => {
  said.length = 0; went.length = 0;
  state.ops = { vehicles: [van], routes: [route], routeStops: [], deliveryInvoices: [], loading: false };
  state.inv = { products: [{ id: 'p1', name: 'Rice' }], inventoryLocations: [], inventoryBalances: [] };
  vi.spyOn(console, 'error').mockImplementation(() => {});
  dom = installMiniDom();
  ({ act } = await import('react'));
  const { createRoot } = await import('react-dom/client');
  root = createRoot(dom.container);
});
afterEach(async () => { await act(async () => root.unmount()); dom.cleanup(); vi.restoreAllMocks(); });
const open = () => act(async () => { root.render(<Vehicles />); });

describe('two warehouses whose name order and age order differ', () => {
  beforeEach(() => {
    state.inv.inventoryLocations = [   // as the page holds them: by name
      { id: 'A', type: 'WAREHOUSE', name: 'Annexe', created_at: '2026-05-01T10:00:00+00:00' },
      { id: 'M', type: 'WAREHOUSE', name: 'Main', created_at: '2026-01-01T10:00:00+00:00' },
    ];
    state.inv.inventoryBalances = [{ location_id: 'A', product_id: 'p1', quantity: 99 }, { location_id: 'M', product_id: 'p1', quantity: 7 }];
  });

  it.each(['load', 'unload'])('%s shows and names the oldest, the one the move takes from', async (kind) => {
    await open();
    await act(async () => { seen.tab('VAN_STOCK'); });
    await act(async () => { seen[kind](van); });
    expect(seen.builder.warehouseName).toBe('Main');
    if (kind === 'load') {
      expect(seen.builder.warehouseItems).toEqual([{ productId: 'p1', productName: 'Rice', available: 7 }]);
      expect(seen.builder.fromNow).toEqual({ p1: 7 });
    } else expect(seen.builder.toNow).toEqual({ p1: 7 });
  });
});

describe('opening a van sale', () => {
  const PLAIN = "The van's stock could not be read, so the sale was not opened. Try again.";
  const press = async () => { await open(); await act(async () => { await seen.vanSale(route); }); };
  const place = { data: { id: 'VL', type: 'VEHICLE', reference_id: 'v1' }, error: null };

  it.each([
    ['500', { data: null, status: 500, error: { message: 'Internal Server Error' } }],
    ['a lost answer', { data: null, status: 0, error: { message: 'TypeError: Failed to fetch' } }],
  ])('%s on either read: a plain sentence and nothing opened', async (_name, failed) => {
    for (const bad of ['inventory_locations', 'inventory_balances']) {
      reply = (t) => (t === bad ? failed : place);
      said.length = 0;
      await press();
      expect([said, went]).toEqual([[PLAIN], []]);
    }
  });

  it('a van that truly has nothing opens the sale with no items', async () => {
    reply = (t) => (t === 'inventory_locations' ? place : { data: [], error: null });
    await press();
    expect(said).toEqual([]);
    expect(went[0][1].state).toMatchObject({ vanItems: [], vehicleLocId: 'VL' });
  });

  it('of two places of the van the oldest is read, then by id', async () => {
    orders.length = 0;
    reply = () => ({ data: null, error: null });
    await press();
    expect(orders).toEqual(['inventory_locations.created_at', 'inventory_locations.id']);
  });

  it('a van with no stock place yet opens it too: that was read', async () => {
    reply = () => ({ data: null, error: null });
    await press();
    expect([said, went.length]).toEqual([[], 1]);
  });
});
