import { describe, it, expect } from 'vitest';
import { createSalesStore } from './salesStore.js';

// Opening Sales reads the device's copy first. A bill saved while that copy
// is still being read is on screen at once; the copy, older than the bill,
// then replaced the list and hid it until the server's answer.
const A = 'shop-a';
const row = (id, extra = {}) => ({ id, tenant_id: A, created_at: `2026-12-10T0${extra.h || 1}:00:00Z`, updated_at: '2026-12-10T01:00:00Z', deleted_at: null, items: [], ...extra });
const COPY = {
  sales: [row('S2', { h: 2 }), row('S1')], invoices: [row('INV-S1', { sale_id: 'S1' })],
  clients: [row('C1', { name: 'C1', outstanding_balance: 100 })], sales_returns: [],
};
const BILL = row('S3', { h: 3, totalAmount: 50, shopId: 'C1', items: [{ id: 'P1', quantity: 1 }], updated_at: undefined });

function opening({ electron = true } = {}) {
  const copy = {}; const server = {};
  const store = createSalesStore({
    client: {}, tenantId: A, electron, today: () => '2026-12-10',
    readCacheThenRevalidate: (table, _q, onRefresh) => new Promise((ok) => { copy[table] = () => ok(COPY[table]); server[table] = onRefresh; }),
  });
  store.subscribe(() => {});
  const done = store.loadAll();
  return { store, copyIn: async () => { Object.values(copy).forEach((f) => f()); await done; }, server };
}
const ids = (rows) => rows.map((r) => r.id);
const save = (store) => {
  store.patchLocal('clients', [{ ...COPY.clients[0], outstanding_balance: 150 }]);
  store.patchLocal('sales', [BILL]);
  store.patchLocal('invoices', [row('INV-S3', { h: 3, sale_id: 'S3' })]);
};

describe('a bill saved before the device copy is shown', () => {
  it('stays on the list, newest first, with its invoice and the balance', async () => {
    const { store, copyIn } = opening();
    save(store);
    await copyIn();
    expect(ids(store.state.sales)).toEqual(['S3', 'S2', 'S1']);
    expect(ids(store.state.invoices)).toEqual(['INV-S3', 'INV-S1']);
    expect(store.state.clients[0].outstanding_balance).toBe(150);
  });

  it('is not shown twice when the copy already has it', async () => {
    const { store, copyIn } = opening();
    COPY.sales.unshift(BILL);
    try { save(store); await copyIn(); } finally { COPY.sales.shift(); }
    expect(ids(store.state.sales)).toEqual(['S3', 'S2', 'S1']);
  });

  it('the server answer replaces the rest; a bill made since the read began stays', async () => {
    const { store, copyIn, server } = opening();
    save(store);
    await copyIn();
    server.sales([row('S2', { h: 2 })]);
    expect(ids(store.state.sales)).toEqual(['S3', 'S2']);
  });

  it('the server answered first: its row of the bill is kept, not ours', async () => {
    const { store, copyIn, server } = opening();
    save(store);
    server.sales([{ ...BILL, totalCogs: 30, bill_no: 'B-3', updated_at: '2026-12-10T03:00:05Z' }]);
    await copyIn();
    expect(store.state.sales).toHaveLength(1);
    expect(store.state.sales[0]).toMatchObject({ id: 'S3', bill_no: 'B-3', totalCogs: 30 });
  });

  it('deleted again before the server answers: it does not come back', async () => {
    const { store, copyIn, server } = opening();
    save(store);
    await copyIn();
    store.onRealtime('sales', { eventType: 'DELETE', old: { id: 'S3' } });
    server.sales([row('S2', { h: 2 })]);
    expect(ids(store.state.sales)).toEqual(['S2']);
  });

  it('deleted again before the copy is shown: it does not come back', async () => {
    const { store, copyIn } = opening();
    save(store);
    store.onRealtime('sales', { eventType: 'DELETE', old: { id: 'S3' } });
    await copyIn();
    expect(ids(store.state.sales)).toEqual(['S2', 'S1']);
  });

  it('nothing is carried into the next open', async () => {
    const { store, copyIn } = opening();
    save(store);
    await copyIn();
    const again = store.loadAll();
    await copyIn(); await again;
    expect(ids(store.state.sales)).toEqual(['S2', 'S1']);
  });

  it('where the server is read directly, nothing changes', async () => {
    const { store, copyIn } = opening({ electron: false });
    save(store);
    await copyIn();
    expect(ids(store.state.sales)).toEqual(['S2', 'S1']);
  });
});
