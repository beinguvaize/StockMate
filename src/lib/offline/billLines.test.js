import 'fake-indexeddb/auto';
import { describe, it, expect, vi, beforeAll, beforeEach } from 'vitest';
import { createClient } from '@supabase/supabase-js';
import { installMiniDom } from '../../test/miniDom.js';
import { fakePostgrest } from '../fakePostgrest.testutil.js';

// The Dashboard on a local-first shop downloads a bill's lines once, not at
// every open, and the bills it shows and keeps on this device are unchanged.
// Real store, adapter, device database, outbox and supabase-js.
const T = '3d666d92-f5b4-44c3-a811-270557ad2fc6';
const ts = (n) => new Date(Date.parse('2026-12-10T00:00:00Z') + n * 60000).toISOString();
const line = (name) => [{ line_no: 1, product_id: 'P1', product_name: name, quantity: 1, rate: 100 }];
const bill = (n, x = {}) => ({ id: `S${n}`, tenant_id: T, shopId: 'C1', totalAmount: '100', paidAmount: '0', created_at: ts(n), updated_at: ts(n), deleted_at: null, date: '2026-12-10', items: [{ id: 'P1', quantity: 1 }], sale_items: line(`Rice ${n}`), ...x });
const { sale_items: _x, ...LINELESS } = bill(2);

let pg; let M;
const client = () => createClient('https://fake.supabase.co', 'anon', { global: { fetch: (...a) => pg.fetch(...a) }, auth: { persistSession: false, autoRefreshToken: false } });
const open = async (lean = true) => {
  pg.requests.length = 0;
  // Each list is read behind the device's copy, and its rows are stored before
  // they are handed over: wait for all four, not for a time.
  const reads = [];
  const read = (table, query, onRefresh, opts) => {
    let landed; reads.push(new Promise((r) => { landed = r; }));
    return M.hook.readCacheThenRevalidate(table, query, (rows) => { onRefresh(rows); landed(); }, opts);
  };
  const s = M.store.createSalesStore({
    client: client(), tenantId: T, lean, electron: true, readCacheThenRevalidate: read,
    cache: { put: M.hook.upsertCachedRows, remove: M.hook.removeCachedRows }, billsHeld: M.cache.billsHeld, today: () => '2026-12-11',
  });
  s.subscribe(() => {});
  await s.loadAll();
  await Promise.all(reads);
  return s;
};
/** Bills whose lines were downloaded. */
const downloaded = () => pg.requests.filter((r) => r.table === 'sales' && r.url.includes('sale_items'))
  .flatMap((r) => (new URL(r.url).searchParams.get('id') || '').replace(/^in\.\(|\)$/g, '').split(',')).sort();
const lineOf = (s, id) => s.state.sales.find((x) => x.id === id).items[0].name;
const copy = async () => (await M.cache.getRecords('sales')).sort((a, b) => (a.id < b.id ? -1 : 1));

beforeAll(installMiniDom);
beforeEach(async () => {
  Object.defineProperty(globalThis, 'navigator', { value: { userAgent: 'Chrome/131', onLine: true }, configurable: true, writable: true });
  vi.resetModules();
  M = { mode: await import('./mode.js'), outbox: await import('./outbox.js'), cache: await import('./cache.js'), hook: await import('./hookAdapter.js'), store: await import('../salesStore.js') };
  await M.cache.clearAll(); await M.outbox.clearOps();
  M.outbox.setActiveOwner(T); M.mode.ensureLocalFirstFor(T);
  pg = fakePostgrest({ sales: [bill(1), bill(2), bill(3)], clients: [], invoices: [], sales_returns: [] });
});

describe('the Dashboard and the lines of bills it already has', () => {
  it('downloads them once; the second open gets the same rows without them', async () => {
    const first = await open();
    expect(downloaded()).toEqual(['S1', 'S2', 'S3']);
    const kept = await copy();
    const second = await open();
    expect(downloaded()).toEqual([]);
    expect(second.state.sales).toEqual(first.state.sales);
    expect(await copy()).toEqual(kept);
    expect(kept.every((r) => r.sale_items.length === 1 && !('_lines' in r))).toBe(true);
  });

  it('downloads only a new bill and an edited one', async () => {
    await open();
    Object.assign(pg.db.sales[0], { updated_at: ts(50), sale_items: line('Edited') });
    pg.db.sales.push(bill(4));
    const s = await open();
    expect(downloaded()).toEqual(['S1', 'S4']);
    expect(lineOf(s, 'S1')).toBe('Edited');
    expect((await copy()).map((r) => r.sale_items[0].product_name)).toEqual(['Edited', 'Rice 2', 'Rice 3', 'Rice 4']);
  });

  it('the sync bringing an edited bill without its lines does not count as having them', async () => {
    await open();
    const { sale_items: _lines, ...head } = Object.assign(pg.db.sales[0], { updated_at: ts(50), sale_items: line('Edited') });
    await M.cache.putRecords('sales', [head]);
    const s = await open();
    expect(downloaded()).toEqual(['S1']);
    expect(lineOf(s, 'S1')).toBe('Edited');
  });

  it('the sync bringing an unchanged bill again costs nothing', async () => {
    await open();
    await M.cache.putRecords('sales', [LINELESS]);
    await open();
    expect(downloaded()).toEqual([]);
  });

  it('a bill changed on this device is read from the server again', async () => {
    await open();
    await M.hook.upsertCachedRow('sales', { ...LINELESS, paidAmount: 40 });
    const s = await open();
    expect(downloaded()).toEqual(['S2']);
    expect(s.state.sales.find((x) => x.id === 'S2').paidAmount).toBe(0);
  });

  it('a bill made on this device: read once when sent, and shown exactly as the server has it', async () => {
    await M.hook.upsertCachedRow('sales', { id: 'S9', tenant_id: T, totalAmount: 100, items: [], onlyHere: true });
    pg.db.sales.push(bill(9));
    const first = await open();
    const second = await open();
    expect(downloaded()).toEqual([]);
    expect(second.state.sales).toEqual(first.state.sales);
    expect(second.state.sales[0].id).toBe('S9');
    expect('onlyHere' in second.state.sales[0]).toBe(false);
  });

  it('a deleted bill goes, and the Sales page still reads every bill whole', async () => {
    await open();
    Object.assign(pg.db.sales[2], { deleted_at: ts(60), updated_at: ts(60) });
    expect((await open()).state.sales.map((x) => x.id)).toEqual(['S2', 'S1']);
    await open(false);
    expect(downloaded()).toEqual(['S1', 'S2']);
  });
});
