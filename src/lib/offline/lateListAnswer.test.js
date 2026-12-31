import 'fake-indexeddb/auto';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { installMiniDom } from '../../test/miniDom.js';

// A list is counted as loaded once this device's copy is on screen, so a second
// read can start, and a bill be paid, while the server is still answering the
// first. An old answer that lands last must not put the screen, or the copy,
// back. Real store, device copy and queue; only the server's answers are played.
const T = '3d666d92-f5b4-44c3-a811-270557ad2fc6';
const at = (min) => `2026-12-10T05:${String(min).padStart(2, '0')}:00Z`;
const bill = (id, made, o = {}) => ({ id, tenant_id: T, created_at: at(made), updated_at: at(made), deleted_at: null, items: [], shopId: null, totalAmount: 300, paidAmount: 0, ...o });
const S1 = bill('S1', 1); const S2 = bill('S2', 2);
const paid = (sum, min) => ({ ...S1, paidAmount: sum, updated_at: at(min) });
let M; let asked; let shown; let store; let server;

const query = (table) => () => new Promise((ok) => { (asked[table] ||= []).push((data) => ok({ data, error: null })); });
const read = (table, onRefresh, opts) => M.hook.readCacheThenRevalidate(table, query(table), (rows) => { onRefresh(rows); shown[table] = (shown[table] || 0) + 1; }, opts);
const answered = async (table, times) => { await vi.waitFor(() => expect(shown[table]).toBe(times)); };
const reads = async (table, times) => { await vi.waitFor(() => expect(asked[table]?.length).toBe(times)); };
const copyOf = async (table) => Object.fromEntries((await M.cache.getRecords(table)).map((r) => [r.id, r]));

beforeEach(async () => {
  installMiniDom();
  Object.defineProperty(globalThis, 'navigator', { value: { userAgent: 'Electron/30', onLine: true, language: 'en' }, configurable: true, writable: true });
  vi.spyOn(console, 'warn').mockImplementation(() => {}); vi.spyOn(console, 'error').mockImplementation(() => {});
  vi.resetModules();
  M = { outbox: await import('./outbox.js'), cache: await import('./cache.js'), hook: await import('./hookAdapter.js'), store: await import('../salesStore.js') };
  await M.cache.clearAll(); M.outbox.setActiveOwner(T); await M.outbox.clearOps();
  await M.cache.putRecords('sales', [S2, S1]);
  asked = {}; shown = {}; server = [];
  const rowsBack = { select: () => rowsBack, eq: () => rowsBack, in: async () => ({ data: server, error: null }) };
  store = M.store.createSalesStore({
    client: { from: () => rowsBack }, tenantId: T, electron: true, today: () => '2026-12-10',
    cache: { put: M.hook.upsertCachedRows, remove: M.hook.removeCachedRows },
    readCacheThenRevalidate: (table, _q, onRefresh, opts) => read(table, onRefresh, opts),
  });
  store.subscribe(() => {});
});
afterEach(() => vi.restoreAllMocks());

const list = () => store.state.sales.map((r) => [r.id, r.paidAmount]);

describe('a list answer that lands late', () => {
  it('asked before a payment, landing after it: the bill stays paid, on screen and in the copy', async () => {
    await store.loadAll(); await reads('sales', 1);
    server = [paid(300, 9)];
    await store.refreshRecords({ saleIds: ['S1'], discoverClients: false });
    expect(list()).toEqual([['S2', 0], ['S1', 300]]);
    asked.sales[0]([S2, S1]); await answered('sales', 1);
    expect(list()).toEqual([['S2', 0], ['S1', 300]]);
    expect((await copyOf('sales')).S1.paidAmount).toBe(300);
  });

  it('two reads, the first answering last: the second one stands', async () => {
    const S4 = bill('S4', 4);
    await store.loadAll(); await reads('sales', 1);
    await store.loadAll(); await reads('sales', 2);
    asked.sales[1]([S4, S2, paid(50, 5)]); await answered('sales', 1);
    asked.sales[0]([S2, S1]); await answered('sales', 2);
    expect(list()).toEqual([['S4', 0], ['S2', 0], ['S1', 50]]);
    const copy = await copyOf('sales');
    expect([copy.S1.paidAmount, !!copy.S4]).toEqual([50, true]);
  });

  it('a payment while two reads are out, the later one having joined the earlier request: still paid', async () => {
    await store.loadAll(); await reads('sales', 1);
    server = [paid(300, 9)];
    await store.refreshRecords({ saleIds: ['S1'], discoverClients: false });
    await store.loadAll(); await reads('sales', 2);
    asked.sales[1]([S2, S1]); await answered('sales', 1);
    asked.sales[0]([S2, S1]); await answered('sales', 2);
    expect(list()).toEqual([['S2', 0], ['S1', 300]]);
  });

  it('answers in order: each replaces the list, and a row changed later on another till wins', async () => {
    await store.loadAll(); await reads('sales', 1);
    server = [paid(50, 5)];
    await store.refreshRecords({ saleIds: ['S1'], discoverClients: false });
    asked.sales[0]([paid(300, 9)]); await answered('sales', 1);
    expect(list()).toEqual([['S1', 300]]);
    await store.loadAll(); await reads('sales', 2);
    asked.sales[1]([S2, paid(0, 12)]); await answered('sales', 2);
    expect(list()).toEqual([['S2', 0], ['S1', 0]]);
    expect((await copyOf('sales')).S1.paidAmount).toBe(0);
  });
});

describe('every list read this way', () => {
  const who = (id, name, balance, min, o = {}) => ({ id, name, tenant_id: T, outstanding_balance: balance, updated_at: at(min), deleted_at: null, ...o });
  const compare = (a, b) => a.name.localeCompare(b.name);
  const opts = { key: 'clients', tenantId: T, delta: { compare } };
  const A = who('a', 'Asha', 100, 1); const B = who('b', 'Binu', 200, 1);

  it('two screens with one list: the one answered late shows the newer answer, not its device copy', async () => {
    const screens = [[], []];
    await read('clients', (r) => { screens[0] = r; }, opts); await reads('clients', 1);
    await read('clients', (r) => { screens[1] = r; }, opts); await reads('clients', 2);
    asked.clients[1]([{ ...A, outstanding_balance: 0, updated_at: at(3) }, B]); await answered('clients', 1);
    asked.clients[0]([A, B]); await answered('clients', 2);
    expect(screens.map((s) => s.map((r) => r.outstanding_balance))).toEqual([[0, 200], [0, 200]]);
  });

  it('a row added, and one removed, while the read was out', async () => {
    let screen = [];
    await read('clients', (r) => { screen = r; }, opts); await reads('clients', 1);
    await M.hook.upsertCachedRows('clients', [who('c', 'Anil', 5, 4)]);
    await M.hook.upsertCachedRows('clients', [who('x', 'Other shop', 5, 4, { tenant_id: 'another' })]);
    await M.hook.removeCachedRows('clients', ['b']);
    asked.clients[0]([A, B]); await answered('clients', 1);
    expect(screen.map((r) => r.id)).toEqual(['c', 'a']);
    expect(Object.keys(await copyOf('clients')).sort()).toEqual(['a', 'c']);
    // Nothing is left behind for the next read: it decides on its own.
    await read('clients', (r) => { screen = r; }, opts); await reads('clients', 2);
    asked.clients[1]([A, B]); await answered('clients', 2);
    expect(screen.map((r) => r.id)).toEqual(['a', 'b']);
  });

  it('a short read of the same table does not put the copy back either', async () => {
    const full = { id: 'p', tenant_id: T, total_amount: 90, paid_amount: 0, bill_no: 'B1', updated_at: at(1), deleted_at: null };
    await read('purchases', () => {}, { key: 'finance:purchases', tenantId: T }); await reads('purchases', 1);
    await read('purchases', () => {}, { key: 'purchases', tenantId: T }); await reads('purchases', 2);
    asked.purchases[1]([{ ...full, paid_amount: 90, updated_at: at(5) }]); await answered('purchases', 1);
    asked.purchases[0]([{ id: 'p', total_amount: 90, paid_amount: 0 }]); await answered('purchases', 2);
    expect((await copyOf('purchases')).p).toMatchObject({ paid_amount: 90, bill_no: 'B1' });
  });

  it('the same screen, asked twice: the late answer is not handed to it again', async () => {
    const mine = { ...opts, owner: {} };
    let screen = [];
    await read('clients', (r) => { screen = r; }, mine); await reads('clients', 1);
    await read('clients', (r) => { screen = r; }, mine); await reads('clients', 2);
    asked.clients[1]([B]); await answered('clients', 1);
    screen = 'what the screen changed since';
    asked.clients[0]([A, B]);
    // A read of its own afterwards is shown, so the late one has been dealt with.
    await read('clients', (r) => { screen = r; }, mine); await reads('clients', 3);
    expect([screen, shown.clients]).toEqual(['what the screen changed since', 1]);
    asked.clients[2]([A]); await answered('clients', 2);
    expect(screen).toEqual([A]);
  });

  it('a newer read that failed does not hide the older answer', async () => {
    let screen = [];
    await read('clients', (r) => { screen = r; }, opts); await reads('clients', 1);
    await M.hook.readCacheThenRevalidate('clients', async () => ({ data: null, error: new Error('timeout') }), () => {}, opts);
    asked.clients[0]([A, B]); await answered('clients', 1);
    expect(screen.map((r) => r.id)).toEqual(['a', 'b']);
  });
});
