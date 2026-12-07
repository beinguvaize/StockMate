import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { createClient } from '@supabase/supabase-js';
import { createSalesStore } from './salesStore.js';
import { fakePostgrest } from './fakePostgrest.testutil.js';
import { readCacheThenRevalidate } from './offline/hookAdapter.js';

/**
 * Every test here counts what the sales area asks the server for, through a
 * REAL supabase-js client whose fetch is a fake PostgREST. "No full-table
 * read" is checked on the wire: a full read is a sales/invoices/clients GET
 * with neither an `id=in.` / `sale_id=in.` filter nor an `updated_at=gt.`.
 */

const A = 'shop-a';
const B = 'shop-b';
const DAY = '2026-11-29';

const sale = (n, extra = {}) => ({
  id: `SAL-${n}`, tenant_id: A, shopId: null, totalAmount: '100.00', paidAmount: '100.00', totalCogs: '60.00',
  paymentStatus: 'PAID', date: DAY, created_at: new Date(Date.parse('2026-11-01T00:00:00Z') + n * 60_000).toISOString(),
  updated_at: '2026-11-29T08:00:00Z', deleted_at: null, invoice_id: null,
  items: [{ id: 'P1', quantity: 1, rate: 100 }],
  sale_items: [{ line_no: 1, product_id: 'P1', product_name: 'Rice', quantity: 1, rate: 100 }],
  ...extra,
});
const clientRow = (id, extra = {}) => ({ id, tenant_id: A, name: id, outstanding_balance: '0', updated_at: '2026-11-29T08:00:00Z', deleted_at: null, ...extra });
const invoice = (id, saleId, extra = {}) => ({ id, tenant_id: A, sale_id: saleId, client_id: 'C1', grand_total: '100', paid_amount: '0', created_at: '2026-11-20T00:00:00Z', updated_at: '2026-11-29T08:00:00Z', deleted_at: null, items: [{ name: 'old copy' }], ...extra });

const FULL_TABLES = ['sales', 'invoices', 'clients'];
const isFullRead = (r) => r.method === 'GET' && FULL_TABLES.includes(r.table)
  && !Object.entries(r.params).some(([k, v]) => (k === 'id' || k === 'sale_id' || k === 'product_id') && v.startsWith('in.'))
  && !r.params.or && !(r.params.updated_at || '').startsWith('gt.');

function setup({ sales = [], clients = [], invoices = [], returns = [], lean = false, ...opts } = {}) {
  const pg = fakePostgrest({ sales, clients, invoices, sales_returns: returns });
  const client = createClient('https://x.supabase.co', 'anon', {
    global: { fetch: pg.fetch },
    auth: { persistSession: false, autoRefreshToken: false },
  });
  const cache = { put: vi.fn(async () => {}), remove: vi.fn(async () => {}) };
  const store = createSalesStore({
    client, tenantId: A, lean, readCacheThenRevalidate, cache, today: () => DAY, batchMs: 400, ...opts,
  });
  store.subscribe(() => {});
  return { pg, store, cache, client };
}

const many = (n) => Array.from({ length: n }, (_, i) => sale(i + 1));

// A request that makes Postgres ORDER the wide nested sales rows -- the read
// that spilled to disk on production (lib/fetchIdsThenRows.js).
const sortsNestedSales = (r) => r.table === 'sales' && /sale_items\(/.test(r.params.select || '') && !!r.params.order;

describe('opening the Sales area (the full read)', () => {
  it('reads every table whole, paged: 1,500 sales = 2 ordered id pages + 6 unordered row batches + 3 others', async () => {
    const { pg, store } = setup({ sales: many(1500), clients: [clientRow('C1')], invoices: [invoice('INV-1', 'SAL-1')] });
    await store.loadAll();
    const byTable = pg.requests.reduce((m, r) => ({ ...m, [r.table]: (m[r.table] || 0) + 1 }), {});
    // Before: { sales: 2 } -- two pages of the nested rows, each sorted whole.
    // After: the two ordered pages carry ids only; the nested rows come by id
    // with no ORDER BY, at most 250 ids per request.
    expect(byTable).toEqual({ sales: 8, clients: 1, invoices: 1, sales_returns: 1 });
    const sales = pg.requests.filter((r) => r.table === 'sales');
    expect(sales.filter((r) => r.params.select === 'id' && r.params.order === 'created_at.desc.nullslast')).toHaveLength(2);
    const batches = sales.filter((r) => (r.params.id || '').startsWith('in.'));
    expect(batches).toHaveLength(6);
    for (const b of batches) {
      expect(b.params.select).toMatch(/^\*,sale_items\(.*sale_item_serials\(serial\)\)$/);
      expect(b.params.order).toBeUndefined();
      expect(b.params.deleted_at).toBe('is.null');
      expect(b.url.length).toBeLessThan(8000);
    }
    expect(pg.requests.some(sortsNestedSales)).toBe(false);
    expect(store.state.sales).toHaveLength(1500);
    // Newest first, numbers coerced, lines from sale_items.
    expect(store.state.sales[0].id).toBe('SAL-1500');
    expect(store.state.sales[0].totalAmount).toBe(100);
    expect(store.state.sales[0].items[0].name ?? store.state.sales[0].items[0].product_name).toBeTruthy();
    // The invoice takes its sale's lines.
    expect(store.state.invoices[0].items).toEqual(store.state.sales.find((s) => s.id === 'SAL-1').items);
  });
});

describe('after this tab saves', () => {
  let ctx;
  beforeEach(async () => {
    ctx = setup({ sales: many(1500), clients: [clientRow('C1'), clientRow('C2')], invoices: [invoice('INV-SAL-1', 'SAL-1')] });
    await ctx.store.loadAll();
    ctx.pg.reset();
  });

  it('a walk-in sale: ONE request, for that sale -- no full-table read', async () => {
    ctx.pg.upsert('sales', sale(2000, { totalCogs: '61.25', updated_at: '2026-11-29T09:00:00Z' }));
    const out = await ctx.store.refreshRecords({ saleIds: ['SAL-2000'], invoiceSaleIds: [], clientIds: [null] });
    expect(out.ok).toBe(true);
    expect(ctx.pg.requests).toHaveLength(1);
    expect(ctx.pg.requests[0].params.id).toBe('in.(SAL-2000)');
    expect(ctx.pg.requests.some(isFullRead)).toBe(false);
    const s = ctx.store.state.sales[0];
    expect(s.id).toBe('SAL-2000');
    expect(s.totalCogs).toBe(61.25);   // the server's figure, not the screen's
    expect(ctx.store.state.sales).toHaveLength(1501);
  });

  it("a credit sale for a client: three requests (sale, its invoice, the client's balance)", async () => {
    ctx.pg.upsert('sales', sale(2001, { shopId: 'C1', paidAmount: '0', paymentStatus: 'PENDING', invoice_id: 'INV-SAL-2001', updated_at: '2026-11-29T09:00:00Z' }));
    ctx.pg.upsert('invoices', invoice('INV-SAL-2001', 'SAL-2001', { created_at: '2026-11-29T09:00:00Z', updated_at: '2026-11-29T09:00:00Z' }));
    ctx.pg.upsert('clients', { id: 'C1', outstanding_balance: '100', updated_at: '2026-11-29T09:00:00Z' });
    await ctx.store.refreshRecords({ saleIds: ['SAL-2001'], invoiceSaleIds: ['SAL-2001'], clientIds: ['C1'] });
    expect(ctx.pg.requests.map((r) => r.table).sort()).toEqual(['clients', 'invoices', 'sales']);
    expect(ctx.pg.requests.some(isFullRead)).toBe(false);
    expect(ctx.store.state.clients.find((c) => c.id === 'C1').outstanding_balance).toBe(100);
    expect(ctx.store.state.invoices[0].id).toBe('INV-SAL-2001');
    expect(ctx.store.state.invoices[0].items).toEqual(ctx.store.state.sales[0].items);
    expect(ctx.store.state.sales[0].invoice_id).toBe('INV-SAL-2001');
  });

  it('a delete: the read-back returns deleted_at and the sale leaves the list', async () => {
    ctx.pg.upsert('sales', { id: 'SAL-5', deleted_at: '2026-11-29T09:00:00Z', updated_at: '2026-11-29T09:00:00Z' });
    await ctx.store.refreshRecords({ saleIds: ['SAL-5'], invoiceSaleIds: ['SAL-5'] });
    expect(ctx.store.state.sales.some((s) => s.id === 'SAL-5')).toBe(false);
    expect(ctx.cache.remove).toHaveBeenCalledWith('sales', ['SAL-5']);
  });

  it('a reversed return (hard-deleted) is removed by id', async () => {
    const c = setup({ sales: [sale(1)], returns: [{ id: 'RET-1', tenant_id: A, sale_id: 'SAL-1', date: DAY }] });
    await c.store.loadAll();
    c.pg.remove('sales_returns', 'RET-1');
    await c.store.refreshRecords({ removedReturnIds: ['RET-1'], saleIds: ['SAL-1'] });
    expect(c.store.state.salesReturns).toEqual([]);
  });

  it('when the read-back fails, the save is still a save and the list says it may be behind', async () => {
    const err = vi.spyOn(console, 'error').mockImplementation(() => {});
    const broken = setup({ sales: [sale(1)] });
    await broken.store.loadAll();
    const failing = createSalesStore({
      client: { from: () => { throw new TypeError('Failed to fetch'); } },
      tenantId: A, readCacheThenRevalidate, today: () => DAY,
    });
    failing.subscribe(() => {});
    const out = await failing.refreshRecords({ saleIds: ['SAL-9'] });
    expect(out.ok).toBe(false);
    expect(failing.state.stale).toMatch(/^Saved\./);
    expect(failing.state.stale).toMatch(/Refresh/);
    expect(err).toHaveBeenCalled();
    err.mockRestore();
  });

  it('a full read that started before the save cannot drop the saved sale', async () => {
    const c = setup({ sales: [sale(1)] });
    await c.store.loadAll();
    // The full read leaves first (its answer, without SAL-2, is fixed now) and
    // is held back until after the save has been read back.
    const release = c.pg.hold((r) => r.table === 'sales' && !r.params.id);
    const fullDone = c.store.loadAll();
    await new Promise((r) => setTimeout(r, 0));
    c.pg.upsert('sales', sale(2, { updated_at: '2026-11-29T09:00:00Z' }));
    await c.store.refreshRecords({ saleIds: ['SAL-2'] });
    expect(c.store.state.sales.some((s) => s.id === 'SAL-2')).toBe(true);
    release();
    await fullDone;
    expect(c.store.state.sales.some((s) => s.id === 'SAL-2')).toBe(true);
  });
});

describe('realtime: another till', () => {
  let ctx;
  beforeEach(async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] });
    ctx = setup({ sales: many(1500), clients: [clientRow('C1')], invoices: [invoice('INV-1', 'SAL-1')] });
    await ctx.store.loadAll();
    ctx.pg.reset();
  });
  afterEach(() => vi.useRealTimers());

  const ev = (eventType, row) => ({ eventType, new: eventType === 'DELETE' ? {} : row, old: eventType === 'DELETE' ? row : {} });

  it('a burst of events becomes one read per table, by id', async () => {
    ctx.pg.upsert('sales', sale(3001, { shopId: 'C1', updated_at: '2026-11-29T09:00:00Z' }));
    ctx.pg.upsert('sales', sale(3002, { updated_at: '2026-11-29T09:00:00Z' }));
    ctx.pg.upsert('invoices', { id: 'INV-1', paid_amount: '100', updated_at: '2026-11-29T09:00:00Z' });
    ctx.store.onRealtime('sales', ev('INSERT', { id: 'SAL-3001', tenant_id: A }));
    ctx.store.onRealtime('sales', ev('INSERT', { id: 'SAL-3002', tenant_id: A }));
    ctx.store.onRealtime('invoices', ev('UPDATE', { id: 'INV-1', tenant_id: A, sale_id: 'SAL-1' }));
    ctx.store.onRealtime('invoices', ev('UPDATE', { id: 'INV-1', tenant_id: A, sale_id: 'SAL-1' }));   // duplicate
    expect(ctx.pg.requests).toHaveLength(0);
    await vi.advanceTimersByTimeAsync(400);
    await vi.runAllTimersAsync();
    const tables = ctx.pg.requests.map((r) => r.table).sort();
    expect(tables).toEqual(['clients', 'invoices', 'sales']);
    expect(ctx.pg.requests.find((r) => r.table === 'sales').params.id).toBe('in.(SAL-3001,SAL-3002,SAL-1)');
    expect(ctx.pg.requests.some(isFullRead)).toBe(false);
    expect(ctx.store.state.sales.slice(0, 2).map((s) => s.id).sort()).toEqual(['SAL-3001', 'SAL-3002']);
    expect(ctx.store.state.invoices.find((i) => i.id === 'INV-1').paid_amount).toBe(100);
  });

  it("a payment on another till: the invoice event also refreshes its sale's paid amount", async () => {
    ctx.pg.upsert('invoices', { id: 'INV-1', paid_amount: '100', updated_at: '2026-11-29T09:00:00Z' });
    ctx.pg.upsert('sales', { id: 'SAL-1', paidAmount: '100', paymentStatus: 'PAID', updated_at: '2026-11-29T09:00:00Z' });
    // Payload without sale_id (only the key changed): found from the invoice read.
    ctx.store.onRealtime('invoices', { eventType: 'UPDATE', new: { id: 'INV-1', tenant_id: A } });
    await vi.runAllTimersAsync();
    expect(ctx.store.state.sales.find((x) => x.id === 'SAL-1').paymentStatus).toBe('PAID');
    expect(ctx.pg.requests.map((r) => r.table)).toEqual(['invoices', 'sales', 'clients']);
    // With sale_id in the payload it is read in the same round.
    ctx.pg.reset();
    ctx.pg.upsert('invoices', { id: 'INV-1', paid_amount: '90', updated_at: '2026-11-29T09:10:00Z' });
    ctx.store.onRealtime('invoices', { eventType: 'UPDATE', new: { id: 'INV-1', tenant_id: A, sale_id: 'SAL-1' } });
    await vi.runAllTimersAsync();
    expect(ctx.pg.requests.map((r) => r.table).sort()).toEqual(['clients', 'invoices', 'sales']);
    expect(ctx.pg.requests.some(isFullRead)).toBe(false);
  });

  it("this tab's own write echoing back costs nothing", async () => {
    ctx.pg.upsert('sales', sale(4000, { updated_at: '2026-11-29T09:00:00Z' }));
    await ctx.store.refreshRecords({ saleIds: ['SAL-4000'] });
    ctx.pg.reset();
    ctx.store.onRealtime('sales', ev('INSERT', { id: 'SAL-4000', tenant_id: A }));
    await vi.runAllTimersAsync();
    expect(ctx.pg.requests).toHaveLength(0);
  });

  it("another shop's event is ignored, and a DELETE removes without a read", async () => {
    ctx.store.onRealtime('sales', ev('INSERT', { id: 'SAL-X', tenant_id: B }));
    ctx.store.onRealtime('invoices', ev('DELETE', { id: 'INV-1' }));
    await vi.runAllTimersAsync();
    expect(ctx.pg.requests).toHaveLength(0);
    expect(ctx.store.state.invoices.some((i) => i.id === 'INV-1')).toBe(false);
  });

  it("a row from another shop in a read result is refused (second lock)", async () => {
    const warn = vi.spyOn(console, 'warn').mockImplementation(() => {});
    // The server misbehaves (say RLS failing open for a global admin): it
    // ignores the tenant filter and hands back shop B's row.
    ctx.pg.opts.ignoreTenantFilter = true;
    ctx.pg.db.sales.push(sale(5000, { tenant_id: B }));
    ctx.store.onRealtime('sales', ev('INSERT', { id: 'SAL-5000', tenant_id: A }));
    await vi.runAllTimersAsync();
    expect(ctx.pg.requests.find((r) => r.table === 'sales')).toBeTruthy();
    expect(ctx.store.state.sales.some((s) => s.id === 'SAL-5000')).toBe(false);
    expect(ctx.cache.put.mock.calls.flatMap(([, rows]) => rows).some((r) => r.tenant_id === B)).toBe(false);
    expect(warn).toHaveBeenCalled();
    warn.mockRestore();
  });

  it('two answers arriving out of order: the newer one wins', async () => {
    vi.useRealTimers();
    // Read 1 leaves with paidAmount 0; then the row changes and read 2 sees 100.
    ctx.pg.upsert('sales', { id: 'SAL-7', paidAmount: '0', updated_at: '2026-11-29T09:00:00Z' });
    const release = ctx.pg.hold((r) => r.table === 'sales');
    const first = ctx.store.refreshRecords({ saleIds: ['SAL-7'] });
    await new Promise((r) => setTimeout(r, 0));
    ctx.pg.upsert('sales', { id: 'SAL-7', paidAmount: '100', updated_at: '2026-11-29T09:05:00Z' });
    await ctx.store.refreshRecords({ saleIds: ['SAL-7'] });
    release();
    await first;
    expect(ctx.store.state.sales.find((s) => s.id === 'SAL-7').paidAmount).toBe(100);
  });

  it('an older copy delivered by a late event does not roll a sale back', async () => {
    let t = Date.parse('2026-11-29T10:00:00Z');
    const c = setup({ sales: [sale(1)], now: () => t });
    await c.store.loadAll();
    c.pg.upsert('sales', { id: 'SAL-1', paidAmount: '40', updated_at: '2026-11-29T10:00:00Z' });
    await c.store.refreshRecords({ saleIds: ['SAL-1'] });
    expect(c.store.state.sales[0].paidAmount).toBe(40);
    // The server now (wrongly, or via a replica behind) serves an older copy.
    c.pg.upsert('sales', { id: 'SAL-1', paidAmount: '100', updated_at: '2026-11-29T08:00:00Z' });
    t += 20_000;                                          // past the own-write window
    c.pg.reset();
    c.store.onRealtime('sales', ev('INSERT', { id: 'SAL-1', tenant_id: A }));
    await vi.runAllTimersAsync();
    expect(c.pg.requests.length).toBeGreaterThan(0);     // it really was read
    expect(c.store.state.sales[0].paidAmount).toBe(40);
  });
});

describe('back to the tab after 30 s', () => {
  it('reads only rows changed since the watermark (less 5 min), using the server clock', async () => {
    const ctx = setup({
      sales: many(1500).map((s, i) => ({ ...s, updated_at: i === 0 ? '2026-11-29T09:30:00Z' : s.updated_at })),
      clients: [clientRow('C1')], invoices: [invoice('INV-1', 'SAL-1')],
    });
    await ctx.store.loadAll();
    expect(ctx.store.watermarks.sales).toBe('2026-11-29T09:30:00.000Z');
    ctx.pg.reset();
    ctx.pg.upsert('sales', sale(1600, { updated_at: '2026-11-29T09:40:00Z' }));
    ctx.pg.upsert('clients', { id: 'C1', outstanding_balance: '250', updated_at: '2026-11-29T09:41:00Z' });

    // A device clock years out changes nothing about the query.
    const real = Date.now; Date.now = () => Date.parse('2031-06-01T00:00:00Z');
    try { await ctx.store.refreshChanged(); } finally { Date.now = real; }

    const byTable = Object.fromEntries(ctx.pg.requests.map((r) => [r.table, r]));
    // sales: the changed ids (ordered, narrow), then those rows by id (unordered).
    expect(ctx.pg.requests).toHaveLength(5);
    const salesReqs = ctx.pg.requests.filter((r) => r.table === 'sales');
    expect(salesReqs[0].params.select).toBe('id');
    expect(salesReqs[0].params.updated_at).toBe('gt.2026-11-29T09:25:00.000Z');
    expect(salesReqs[1].params.id).toMatch(/^in\./);
    expect(salesReqs[1].params.select).toMatch(/sale_items\(/);
    expect(ctx.pg.requests.some(sortsNestedSales)).toBe(false);
    expect(byTable.invoices.params.updated_at).toMatch(/^gt\./);
    expect(byTable.clients.params.updated_at).toMatch(/^gt\./);
    expect(byTable.sales_returns).toBeTruthy();          // whole: hard deletes
    expect(ctx.pg.requests.some(isFullRead)).toBe(false);
    // The rows inside the overlap come back again; merging them is a no-op.
    expect(byTable.sales.bytes).toBeLessThan(5_000);
    expect(ctx.store.state.sales).toHaveLength(1501);
    expect(ctx.store.state.clients[0].outstanding_balance).toBe(250);
    expect(ctx.store.watermarks.sales).toBe('2026-11-29T09:40:00.000Z');
  });

  it('a sale deleted on another till (soft delete) disappears on focus', async () => {
    const ctx = setup({ sales: [sale(1), sale(2)] });
    await ctx.store.loadAll();
    ctx.pg.upsert('sales', { id: 'SAL-1', deleted_at: '2026-11-29T09:00:00Z', updated_at: '2026-11-29T09:00:00Z' });
    await ctx.store.refreshChanged();
    expect(ctx.store.state.sales.map((s) => s.id)).toEqual(['SAL-2']);
  });

  it('the first focus of a new day is the full read (the reconcile)', async () => {
    let day = DAY;
    const ctx = setup({ sales: [sale(1)], today: () => day });
    await ctx.store.loadAll();
    ctx.pg.reset();
    day = '2026-11-30';
    await ctx.store.refreshChanged();
    expect(ctx.pg.requests.filter(isFullRead).length).toBe(3);
  });

  it('a hard-deleted return elsewhere disappears on focus (returns are re-read whole)', async () => {
    const ctx = setup({ sales: [sale(1)], returns: [{ id: 'RET-1', tenant_id: A, sale_id: 'SAL-1', date: DAY }] });
    await ctx.store.loadAll();
    ctx.pg.remove('sales_returns', 'RET-1');
    await ctx.store.refreshChanged();
    expect(ctx.store.state.salesReturns).toEqual([]);
  });
});

describe('the merged list equals a fresh full read', () => {
  it('after a save, an edit, a payment, a delete and a realtime insert, every figure matches', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] });
    // SAL-1 sold two phones; its invoice (INV-SAL-1) prints their IMEIs.
    const withSerials = { sale_items: [{ line_no: 1, product_id: 'PH1', product_name: 'Phone', quantity: 2, rate: 9000, sale_item_serials: [{ serial: 'IMEI-111' }, { serial: 'IMEI-222' }] }] };
    const ctx = setup({
      sales: many(1200).map((s, i) => (i % 7 === 0 ? { ...s, shopId: 'C1', paidAmount: '20', paymentStatus: 'PARTIAL' } : s))
        .map((s) => (s.id === 'SAL-1' ? { ...s, ...withSerials } : s)),
      clients: [clientRow('C1', { outstanding_balance: '5000' })],
      invoices: [invoice('INV-SAL-1', 'SAL-1')],
    });
    await ctx.store.loadAll();
    const t = (m) => `2026-11-29T09:${String(m).padStart(2, '0')}:00Z`;
    ctx.pg.upsert('sales', sale(1300, { shopId: 'C1', paidAmount: '0', paymentStatus: 'PENDING', updated_at: t(1) }));
    ctx.pg.upsert('clients', { id: 'C1', outstanding_balance: '5100', updated_at: t(1) });
    await ctx.store.refreshRecords({ saleIds: ['SAL-1300'], invoiceSaleIds: ['SAL-1300'], clientIds: ['C1'] });
    ctx.pg.upsert('sales', { id: 'SAL-8', totalAmount: '80.00', totalCogs: '44.00', sale_items: [{ line_no: 1, product_id: 'P2', product_name: 'Dal', quantity: 2, rate: 40 }], updated_at: t(2) });
    await ctx.store.refreshRecords({ saleIds: ['SAL-8'], invoiceSaleIds: ['SAL-8'] });
    ctx.pg.upsert('sales', { id: 'SAL-1', paidAmount: '100', paymentStatus: 'PAID', updated_at: t(3) });
    ctx.pg.upsert('invoices', { id: 'INV-SAL-1', paid_amount: '100', updated_at: t(3) });
    await ctx.store.refreshRecords({ saleIds: ['SAL-1'], invoiceSaleIds: ['SAL-1'], clientIds: ['C1'] });
    ctx.pg.upsert('sales', { id: 'SAL-9', deleted_at: t(4), updated_at: t(4) });
    await ctx.store.refreshRecords({ saleIds: ['SAL-9'] });
    ctx.pg.upsert('sales', sale(1301, { updated_at: t(5) }));
    ctx.store.onRealtime('sales', { eventType: 'INSERT', new: { id: 'SAL-1301', tenant_id: A } });
    await vi.runAllTimersAsync();
    vi.useRealTimers();

    const fresh = setup({});
    fresh.pg.db.sales = ctx.pg.db.sales; fresh.pg.db.clients = ctx.pg.db.clients;
    fresh.pg.db.invoices = ctx.pg.db.invoices; fresh.pg.db.sales_returns = ctx.pg.db.sales_returns;
    await fresh.store.loadAll();

    const strip = (xs) => xs.map(({ updated_at: _u, ...r }) => r);
    expect(strip(ctx.store.state.sales)).toEqual(strip(fresh.store.state.sales));
    expect(strip(ctx.store.state.clients)).toEqual(strip(fresh.store.state.clients));
    expect(strip(ctx.store.state.invoices)).toEqual(strip(fresh.store.state.invoices));

    // The figures screens compute from the list (today's takings, unpaid
    // totals, top sellers) are therefore identical too.
    const today = (xs) => xs.filter((s) => s.date === DAY && !s.voided_at).reduce((a, s) => a + s.totalAmount, 0);
    const unpaid = (xs) => xs.reduce((a, s) => a + Math.max(0, s.totalAmount - (s.paidAmount || 0)), 0);
    expect(today(ctx.store.state.sales)).toBe(today(fresh.store.state.sales));
    expect(unpaid(ctx.store.state.sales)).toBe(unpaid(fresh.store.state.sales));

    // Serials survive every path, on the sale and on the invoice whose
    // receipt prints them (POSReceipt reads invoice.items[].imeis).
    for (const st of [ctx.store.state, fresh.store.state]) {
      expect(st.sales.find((x) => x.id === 'SAL-1').items[0].imeis).toEqual(['IMEI-111', 'IMEI-222']);
      expect(st.invoices.find((x) => x.id === 'INV-SAL-1').items[0].imeis).toEqual(['IMEI-111', 'IMEI-222']);
    }
    // And no read on either side sorted the wide nested rows.
    expect([...ctx.pg.requests, ...fresh.pg.requests].some(sortsNestedSales)).toBe(false);
  });
});

describe('local-first (desktop) cache and the outbox', () => {
  it('a queued sale stays on screen through every kind of refresh; server rows go to the cache', async () => {
    const queued = { id: 'SAL-LOCAL', tenant_id: A, totalAmount: 55, created_at: '2026-11-29T12:00:00Z', items: [] };
    const cachedRead = vi.fn(async (table, queryFn) => {
      const res = await queryFn();
      const rows = res.data || [];
      // The adapter puts back what is still in the outbox (hookAdapter.js).
      return table === 'sales' ? [queued, ...rows] : rows;
    });
    const ctx = setup({ sales: [sale(1)], readCacheThenRevalidate: cachedRead, electron: true });
    await ctx.store.loadAll();
    expect(ctx.store.state.sales.map((s) => s.id)).toContain('SAL-LOCAL');
    ctx.pg.upsert('sales', sale(2, { updated_at: '2026-11-29T09:00:00Z' }));
    await ctx.store.refreshRecords({ saleIds: ['SAL-2'] });
    await ctx.store.refreshChanged();
    expect(ctx.store.state.sales.map((s) => s.id)).toEqual(expect.arrayContaining(['SAL-LOCAL', 'SAL-2', 'SAL-1']));
    const putSales = ctx.cache.put.mock.calls.filter(([t]) => t === 'sales').flatMap(([, rows]) => rows.map((r) => r.id));
    expect(putSales).toContain('SAL-2');
    expect(putSales).not.toContain('SAL-LOCAL');
  });

  it('a store left behind by a shop switch never writes to the cache or the screen', async () => {
    const ctx = setup({ sales: [sale(1)] });
    await ctx.store.loadAll();
    const seen = [];
    ctx.store.subscribe((s) => seen.push(s));
    ctx.store.dispose();
    ctx.pg.upsert('sales', sale(2, { updated_at: '2026-11-29T09:00:00Z' }));
    ctx.cache.put.mockClear();
    await ctx.store.refreshRecords({ saleIds: ['SAL-2'] });
    expect(ctx.cache.put).not.toHaveBeenCalled();
    expect(seen).toHaveLength(0);
  });
});
