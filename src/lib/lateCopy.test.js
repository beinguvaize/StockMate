import 'fake-indexeddb/auto';
import { describe, it, expect, vi, beforeAll, beforeEach, afterAll } from 'vitest';
import { createClient } from '@supabase/supabase-js';
import { installMiniDom } from '../test/miniDom.js';
import { fakePostgrest } from './fakePostgrest.testutil.js';

/**
 * A web shop's sales lists when this device's storage answers after the
 * server. The real store, adapter, cache and outbox run; only the server is
 * fake, and the copy of one table can be made slow.
 */
const slow = {};
vi.mock('./offline/cache.js', async (orig) => {
  const real = await orig();
  return { ...real, getRecords: async (t) => { const rows = await real.getRecords(t); if (slow[t]) await wait(slow[t]); return rows; } };
});
const wait = (ms) => new Promise((r) => setTimeout(r, ms));

const T = 'shop-a';
const at = (n) => new Date(Date.parse('2026-12-10T00:00:00Z') + n * 60_000).toISOString();
const row = (o) => ({ tenant_id: T, deleted_at: null, ...o });
const bill = (n) => row({ id: `S${n}`, totalAmount: '100', created_at: at(n), updated_at: at(n), items: [], sale_items: [{ line_no: 1, product_id: 'P1', product_name: 'Rice', quantity: 1, rate: 100 }] });
const invoice = (n) => row({ id: `INV-S${n}`, sale_id: `S${n}`, client_id: 'C1', created_at: at(n), updated_at: at(n), items: [{ name: 'stored on the invoice' }] });
const client = (balance, n) => row({ id: 'C1', name: 'One', outstanding_balance: String(balance), updated_at: at(n) });
const upTo = (n, make) => Array.from({ length: n }, (_, i) => make(i + 1));

let dom; let pg; let held; let answered; let cache; let outbox; let hook; let eng; let createSalesStore;

beforeAll(async () => {
  dom = installMiniDom();
  Object.defineProperty(globalThis, 'navigator', { value: { userAgent: 'Mozilla/5.0 Chrome/131', onLine: true, language: 'en' }, configurable: true, writable: true });
  localStorage.setItem('sm-auth-token', JSON.stringify({
    access_token: 't', refresh_token: 'r', token_type: 'bearer', expires_in: 3600, expires_at: Math.floor(Date.now() / 1000) + 86400, user: { id: 'u1', aud: 'authenticated' },
  }));
  vi.stubEnv('VITE_SUPABASE_URL', 'https://fake.supabase.co'); vi.stubEnv('VITE_SUPABASE_ANON_KEY', 'anon');
  globalThis.fetch = async (input, init) => {
    const res = await pg.fetch(input, init);   // the answer is worked out now, and arrives later
    const url = String(input?.url || input);
    if (!url.includes('/rpc/')) {
      answered.add(new URL(url).pathname.split('/').pop());
      if (held) await held;
    }
    return res;
  };
  const mode = await import('./offline/mode.js');
  cache = await import('./offline/cache.js'); outbox = await import('./offline/outbox.js');
  hook = await import('./offline/hookAdapter.js'); eng = await import('./offline/syncEngine.js');
  ({ createSalesStore } = await import('./salesStore.js'));
  mode.configureLocalFirst(T); outbox.setActiveOwner(T);
  expect(mode.localFirstEnabled()).toBe(true);
});
afterAll(() => { dom.cleanup(); vi.unstubAllEnvs(); });

beforeEach(async () => {
  held = null; answered = new Set(); for (const k of Object.keys(slow)) delete slow[k];
  await cache.clearAll();
  for (const op of await outbox.allOps()) await outbox.removeOp(op.opId);   // eslint-disable-line no-await-in-loop
  pg = fakePostgrest({
    sales: upTo(5, bill), invoices: upTo(5, invoice), clients: [client(500, 5)], sales_returns: [row({ id: 'R1', date: '2026-12-10' })],
  }, { rpc: { process_sale: (b, db) => { db.sales.push({ ...bill(90), id: b.p_id }); return { ok: true }; } } });
  // What this device kept from yesterday: three of the five bills.
  await cache.putRecords('sales', upTo(3, bill)); await cache.putRecords('invoices', upTo(3, invoice)); await cache.putRecords('clients', [client(300, 3)]);
});

const open = (opts = {}) => {
  const store = createSalesStore({
    ...opts,
    client: createClient('https://fake.supabase.co', 'anon', { global: { fetch: (...a) => globalThis.fetch(...a) }, auth: { persistSession: false, autoRefreshToken: false } }),
    tenantId: T, electron: true, readCacheThenRevalidate: hook.readCacheThenRevalidate,
    cache: { put: hook.upsertCachedRows, remove: hook.removeCachedRows },
  });
  store.subscribe(() => {});
  return store;
};
const ids = (rows) => rows.map((r) => r.id).sort();
const FIVE = ['S1', 'S2', 'S3', 'S4', 'S5'];
// As the page saves: queued, kept on the device, then put on screen (useSales).
const saveOffline = async (id, store) => {
  const saved = row({ id, totalAmount: 250, items: [], created_at: at(80) });
  await hook.queueFirst([{ table: 'process_sale', type: 'rpc', payload: { p_id: id, p_tenant_id: T } }], 'sale');
  await hook.upsertCachedRow('sales', saved);
  store?.patchLocal('sales', [saved]);
};
/** Keeps the server's answers back until the returned function is called. */
const holdAnswers = () => {
  let release;
  held = new Promise((r) => { release = r; });
  return () => { held = null; release(); };
};
/** The server has worked out its answer for the bills (it has not arrived). */
const billsAsked = () => vi.waitFor(() => expect(answered.has('sales')).toBe(true), { timeout: 5000 });
/** The server's list is on screen: S4 and S5 are only there. */
const listArrived = (store) => vi.waitFor(() => expect(ids(store.state.sales)).toEqual(expect.arrayContaining(['S4', 'S5'])), { timeout: 5000 });
// What the list does once it is on screen has no signal of its own.
const settle = () => wait(100);

describe("the device's copy arrives after the server's rows", () => {
  it.each(['sales', 'clients', 'invoices', 'sales_returns'])('a slow copy of %s puts nothing old back on screen', async (table) => {
    slow[table] = 120;
    const store = open();
    await store.loadAll(); await wait(200);
    expect(ids(store.state.sales)).toEqual(FIVE);
    expect(ids(store.state.invoices)).toEqual(FIVE.map((s) => `INV-${s}`));
    expect(store.state.clients[0].outstanding_balance).toBe(500);
    expect(ids(store.state.salesReturns)).toEqual(['R1']);
    expect(store.watermarks.clients).toBe(at(5));
  });

  it('invoices the server gave first still take the lines of their bills', async () => {
    slow.clients = 120;
    const store = open();
    await store.loadAll(); await wait(200);
    for (const inv of store.state.invoices) expect(inv.items).toEqual(store.state.sales.find((s) => s.id === inv.sale_id).items);
  });

  it('a copy that is on time is shown first, as before', async () => {
    const release = holdAnswers();
    const store = open();
    await store.loadAll();
    expect(ids(store.state.sales)).toEqual(['S1', 'S2', 'S3']);
    release();
    await listArrived(store);
    expect(ids(store.state.sales)).toEqual(FIVE);
  });
});

describe("this device's own bills stay on screen, once", () => {
  const shows = (store, id) => store.state.sales.filter((s) => s.id === id).length;

  it('waiting to be sent, with a slow copy', async () => {
    await saveOffline('Q1'); slow.clients = 120;
    const store = open();
    await store.loadAll(); await wait(200);
    expect(ids(store.state.sales)).toEqual(['Q1', ...FIVE]);
  });

  // Without the store: only the fresh read of the device's copy can put the bill
  // on screen. With it, as the page saves: it must not show twice.
  it.each([['from the copy alone', false], ['already on screen', true]])('saved while the server was answering, %s', async (_, onScreen) => {
    const release = holdAnswers();
    const store = open();
    await store.loadAll(); await billsAsked();
    await saveOffline('Q2', onScreen ? store : undefined);
    release();
    await listArrived(store); await settle();
    expect(shows(store, 'Q2')).toBe(1);
    expect((await outbox.allOps())).toHaveLength(1);
  });

  it('sent while the server was answering', async () => {
    await saveOffline('Q3');
    const release = holdAnswers();
    const store = open();
    await store.loadAll(); await billsAsked();
    expect(await eng.pushOutbox()).toEqual({ sent: 1, skipped: 0 });
    release();
    await listArrived(store); await settle();
    expect(shows(store, 'Q3')).toBe(1);
    expect(pg.requests.filter((r) => r.table === 'rpc/process_sale')).toHaveLength(1);
    await store.loadAll(); await wait(300);
    expect(shows(store, 'Q3')).toBe(1);
  });

  it('sent, then voided, while the Dashboard list was being read: it stays gone', async () => {
    await saveOffline('Q4');
    const release = holdAnswers();
    const store = open({ lean: true });
    await store.loadAll(); await billsAsked();
    await eng.pushOutbox();
    Object.assign(pg.db.sales.find((s) => s.id === 'Q4'), { deleted_at: at(95), updated_at: at(95) });
    await hook.removeCachedRows('sales', ['Q4']);   // what a void does to this device's copy
    release();
    await listArrived(store); await settle();
    expect(ids(store.state.sales)).toEqual(FIVE);
  });
});

describe.each(['expenses', 'estimates'])('%s changed here while the list is being read', (table) => {
  // The server's answer is worked out when asked and held until release().
  const read = async () => {
    let release; let asked;
    const answer = new Promise((r) => { release = r; });
    const started = new Promise((r) => { asked = r; });
    const shown = new Promise((resolve) => {
      hook.readCacheThenRevalidate(table, async () => {
        const data = pg.db[table].filter((r) => !r.deleted_at).map((r) => ({ ...r }));
        asked();
        await answer;
        return { data, error: null };
      }, (rows) => resolve(ids(rows)));
    });
    await started;
    return { shown, release };
  };
  beforeEach(async () => {
    pg.db[table] = [row({ id: 'E1', updated_at: at(1) }), row({ id: 'E2', updated_at: at(2) })];
    await cache.putRecords(table, pg.db[table]);
  });

  it('a deleted one stays gone when its delete is sent meanwhile', async () => {
    await hook.queueFirst({ table, type: 'delete', payload: { id: 'E1' } }, 'delete');
    pg.db[table][0].deleted_at = at(3);              // the server has just taken the delete
    const { shown, release } = await read();
    for (const op of await outbox.allOps()) await outbox.removeOp(op.opId);   // eslint-disable-line no-await-in-loop
    release();
    expect(await shown).toEqual(['E2']);
  });

  it('one made here and deleted here stays gone when both are sent meanwhile', async () => {
    await cache.putRecords(table, [row({ id: 'N1' })]);
    await hook.queueFirst({ table, type: 'insert', payload: row({ id: 'N1' }) }, 'add');
    await hook.queueFirst({ table, type: 'delete', payload: { id: 'N1' } }, 'delete');
    const { shown, release } = await read();
    for (const op of await outbox.allOps()) await outbox.removeOp(op.opId);   // eslint-disable-line no-await-in-loop
    release();
    expect(await shown).toEqual(['E1', 'E2']);
  });

  it('a changed one that is gone from the server is not put back', async () => {
    await hook.queueFirst({ table, type: 'update', payload: { id: 'E1', note: 'x' } }, 'edit');
    pg.db[table][0].deleted_at = at(3);
    const { shown, release } = await read();
    for (const op of await outbox.allOps()) await outbox.removeOp(op.opId);   // eslint-disable-line no-await-in-loop
    release();
    expect(await shown).toEqual(['E2']);
  });

  it('a new one sent meanwhile stays on screen', async () => {
    await cache.putRecords(table, [row({ id: 'N2' })]);
    await hook.queueFirst({ table, type: 'insert', payload: row({ id: 'N2' }) }, 'add');
    const { shown, release } = await read();
    for (const op of await outbox.allOps()) await outbox.removeOp(op.opId);   // eslint-disable-line no-await-in-loop
    release();
    expect(await shown).toEqual(['E1', 'E2', 'N2']);
  });
});
