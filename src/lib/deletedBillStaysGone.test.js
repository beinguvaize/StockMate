import { describe, it, expect, vi } from 'vitest';
import { createClient } from '@supabase/supabase-js';
import { createSalesStore } from './salesStore.js';
import { fakePostgrest } from './fakePostgrest.testutil.js';

// The store puts a bill this tab just saved back over a full read that began
// before the save. It must not do that for a bill that has since been deleted:
// it came back on Refresh for two minutes. Real supabase-js client, fake server.
const A = 'shop-a';
const DAY = '2026-12-10';
const NEW = { updated_at: '2026-12-10T09:00:00Z' };
const GONE = { deleted_at: '2026-12-10T09:05:00Z', voided_at: '2026-12-10T09:05:00Z', status: 'VOIDED', paymentStatus: 'VOIDED', updated_at: '2026-12-10T09:05:00Z' };
const sale = (id, extra = {}) => ({ id, tenant_id: A, shopId: null, totalAmount: '100', paidAmount: '100', paymentStatus: 'PAID', date: DAY, created_at: `${DAY}T08:00:00Z`, updated_at: '2026-12-10T08:00:00Z', deleted_at: null, invoice_id: null, items: [], sale_items: [], ...extra });
const invoice = (id, saleId, extra = {}) => ({ id, tenant_id: A, sale_id: saleId, client_id: null, grand_total: '100', paid_amount: '100', created_at: `${DAY}T08:00:00Z`, updated_at: '2026-12-10T08:00:00Z', deleted_at: null, items: [], ...extra });

function setup() {
  const pg = fakePostgrest({ sales: [sale('S1'), sale('S2')], clients: [{ id: 'C1', tenant_id: A, name: 'C1', outstanding_balance: '0', updated_at: '2026-12-10T08:00:00Z', deleted_at: null }], invoices: [invoice('INV-S1', 'S1'), invoice('INV-S2', 'S2')], sales_returns: [] });
  const client = createClient('https://x.supabase.co', 'anon', { global: { fetch: pg.fetch }, auth: { persistSession: false, autoRefreshToken: false } });
  let duringRead = null;   // what happens while a full read is on its way
  const store = createSalesStore({
    client, tenantId: A, today: () => DAY, batchMs: 0,
    cache: { put: vi.fn(async () => {}), remove: vi.fn(async () => {}) },
    readCacheThenRevalidate: async (_t, read) => { const { data, error } = await read(); if (error) throw error; await duringRead?.(); return data; },
  });
  store.subscribe(() => {});
  const ids = () => ({ sales: store.state.sales.map((s) => s.id).sort(), invoices: store.state.invoices.map((i) => i.id).sort() });
  const readBack = (id) => store.refreshRecords({ saleIds: [id], invoiceSaleIds: [id] });
  const remove = (id) => { pg.upsert('sales', { id, ...GONE }); pg.upsert('invoices', { id: `INV-${id}`, deleted_at: GONE.deleted_at, updated_at: GONE.updated_at }); };
  const add = (id) => { pg.upsert('sales', sale(id, NEW)); pg.upsert('invoices', invoice(`INV-${id}`, id, NEW)); };
  return { store, ids, readBack, remove, add, during: (fn) => { duringRead = fn; } };
}
const REST = { sales: ['S2'], invoices: ['INV-S2'] };

describe('a deleted bill stays gone on Refresh', () => {
  it('deleted here: the bill and its invoice', async () => {
    const t = setup(); await t.store.loadAll();
    t.remove('S1'); await t.readBack('S1');
    expect(t.ids()).toEqual(REST);
    await t.store.loadAll();
    expect(t.ids()).toEqual(REST);
  });

  it('saved here a moment before it was deleted here', async () => {
    const t = setup(); await t.store.loadAll();
    t.add('S3'); await t.readBack('S3');
    t.remove('S3'); await t.readBack('S3');
    await t.store.loadAll();
    expect(t.ids().sales).toEqual(['S1', 'S2']);
    expect(t.ids().invoices).toEqual(['INV-S1', 'INV-S2']);
  });

  it('saved here, then deleted on another till', async () => {
    const t = setup(); await t.store.loadAll();
    await t.readBack('S1');
    t.remove('S1'); await t.store.refreshChanged();
    expect(t.ids()).toEqual(REST);
    await t.store.loadAll();
    expect(t.ids()).toEqual(REST);
  });

  it('erased on another till (a DELETE event)', async () => {
    const t = setup(); await t.store.loadAll();
    await t.readBack('S1');
    t.remove('S1');
    t.store.onRealtime('sales', { eventType: 'DELETE', old: { id: 'S1' } });
    t.store.onRealtime('invoices', { eventType: 'DELETE', old: { id: 'INV-S1' } });
    await t.store.loadAll();
    expect(t.ids()).toEqual(REST);
  });
});

it('unchanged: a bill saved while a full read was on its way is still put back', async () => {
  const t = setup(); await t.store.loadAll();
  let once = true;
  t.during(async () => { if (once) { once = false; t.add('S3'); await t.readBack('S3'); } });
  await t.store.loadAll();
  expect(t.ids()).toEqual({ sales: ['S1', 'S2', 'S3'], invoices: ['INV-S1', 'INV-S2', 'INV-S3'] });
});
