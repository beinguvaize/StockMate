import 'fake-indexeddb/auto';
import { describe, it, expect, vi, beforeAll, beforeEach, afterAll } from 'vitest';
import { createClient } from '@supabase/supabase-js';
import { installMiniDom } from '../../test/miniDom.js';
import { fakePostgrest } from '../fakePostgrest.testutil.js';

/**
 * New invoice (Invoices > New invoice) on a device-first install: the bill is
 * kept on the device and sent by the sync engine; its invoice shows in the
 * Invoices list at once, marked as waiting and with no number, and becomes the
 * server's invoice (with the server's number) after the sync -- once.
 * ==========================================================================
 *
 * Runs the REAL outbox, cache, hookAdapter, sync engine and sales store on a
 * browser user agent with local-first on, against an in-memory PostgREST
 * whose process_sale writes the bill AND its invoice ('INV-' + id, numbered
 * by the server) and, like the real one, does nothing on a resend.
 */

const DEMO_ID = '3d666d92-f5b4-44c3-a811-270557ad2fc6';
const OTHER = 'shop-not-in-rollout';
const CLIENT = { id: 'C-1', name: 'A client', tenant_id: DEMO_ID };

let refuse = null;     // a message: process_sale answers 400
let dropAfter = false; // the server commits, then the answer is lost
let nextNo = 41;
const pg = fakePostgrest({}, {
  rpc: {
    process_sale: (body, db) => {
      db.sales ||= []; db.invoices ||= [];
      // The replay guard: a bill that is already there is not written again.
      if (db.sales.some((s) => s.id === body.p_id)) return null;
      db.sales.push({
        id: body.p_id, tenant_id: body.p_tenant_id, shopId: body.p_shop_id, totalAmount: String(body.p_total_amount ?? 0),
        created_at: '2026-12-12T10:00:00Z', updated_at: '2026-12-12T10:00:00Z', deleted_at: null, items: [],
      });
      if (body.p_shop_id) {
        nextNo += 1;
        db.invoices.push({
          id: `INV-${body.p_id}`, tenant_id: body.p_tenant_id, sale_id: body.p_id, client_id: body.p_shop_id,
          invoice_number: `INV-${String(nextNo).padStart(4, '0')}`, grand_total: String(body.p_total_amount),
          paid_amount: String(body.p_paid_amount ?? 0), payment_status: 'UNPAID', items: body.p_items,
          created_at: '2026-12-12T10:00:00Z', updated_at: '2026-12-12T10:00:00Z', deleted_at: null,
        });
      }
      return null;
    },
  },
});
const fetchImpl = async (input, init = {}) => {
  const u = String(typeof input === 'string' ? input : input.url);
  if (globalThis.navigator.onLine === false) throw new TypeError('Failed to fetch');
  if (refuse && u.includes('/rest/v1/rpc/process_sale')) {
    pg.requests.push({ method: 'POST', table: 'rpc/process_sale', params: {}, entries: [], url: u, refused: true });
    return new Response(JSON.stringify({ message: refuse }), { status: 400, headers: { 'content-type': 'application/json' } });
  }
  if (dropAfter && u.includes('/rest/v1/rpc/process_sale')) {
    await pg.fetch(input, init);              // committed on the server...
    throw new TypeError('Failed to fetch');   // ...and the answer never came
  }
  return pg.fetch(input, init);
};

let dom; let mode; let outbox; let eng; let hook; let saleWrite; let salesStore; let waiting;

const setOnline = (v) => { globalThis.navigator.onLine = v; };
const sent = () => pg.requests.filter((r) => r.table === 'rpc/process_sale' && !r.refused).map((r) => r.body?.p_id);

const deps = () => ({
  isElectron: () => hook.isElectron() || mode.localFirstEnabled(),
  queueFirst: hook.queueFirst,
  queueAfterTransportFailure: hook.queueAfterTransportFailure,
  restRpc: async (fn, p) => (await import('../supabase.js')).restRpc(fn, p),
  isOfflineError: hook.isOfflineError,
});
const rpcParams = (id, shop = CLIENT.id) => ({
  p_id: id, p_tenant_id: DEMO_ID, p_shop_id: shop, p_total_amount: 1180, p_paid_amount: 0, p_items: [],
  p_payment_method: 'CASH', p_payment_status: 'PENDING', p_date: '2026-12-12',
});

/**
 * What the New invoice screen does on a device-first install: placeSale
 * (sendSale + the optimistic bill), then, as the bill was queued,
 * useSales.addWaitingInvoice.
 */
async function newInvoice(id, { shop = CLIENT.id } = {}) {
  const p = rpcParams(id, shop);
  const out = await saleWrite.sendSale(deps(), { id, rpcParams: p, saleOps: [{ table: 'process_sale', type: 'rpc', payload: p }] });
  if (out.kind === 'queued') {
    await hook.upsertCachedRow('sales', { id, tenant_id: DEMO_ID, shopId: shop, totalAmount: 1180, items: [], created_at: '2026-12-12T09:00:00Z', date: '2026-12-12' });
    const row = waiting.waitingInvoiceRow({
      saleId: id, tenantId: DEMO_ID, client: shop === CLIENT.id ? CLIENT : null,
      items: [], totalAmount: 1180, paidAmount: 0, date: '2026-12-12', now: '2026-12-12T09:00:00Z',
    });
    if (row) await hook.upsertCachedRow('invoices', row);
  }
  return out;
}

const client = () => createClient('https://fake.supabase.co', 'anon', {
  global: { fetch: fetchImpl }, auth: { persistSession: false, autoRefreshToken: false },
});
const openInvoices = () => {
  const store = salesStore.createSalesStore({
    client: client(), tenantId: DEMO_ID, electron: true,
    readCacheThenRevalidate: hook.readCacheThenRevalidate,
    cache: { put: hook.upsertCachedRows, remove: hook.removeCachedRows },
    today: () => '2026-12-12',
  });
  store.subscribe(() => {});
  return store;
};
const OLD = {
  id: 'INV-OLD', tenant_id: DEMO_ID, sale_id: 'S-OLD', invoice_number: 'INV-0040', grand_total: '100',
  created_at: '2026-12-10T10:00:00Z', updated_at: '2026-12-10T10:00:00Z', deleted_at: null,
};
const invIds = (store) => store.state.invoices.map((i) => i.id).sort();
const inv = (store, id) => store.state.invoices.find((i) => i.id === id);

beforeAll(async () => {
  dom = installMiniDom();
  Object.defineProperty(globalThis, 'navigator', {
    value: { userAgent: 'Mozilla/5.0 (Macintosh) Chrome/131', platform: 'node', onLine: true, language: 'en' },
    configurable: true, writable: true,
  });
  localStorage.setItem('sm-auth-token', JSON.stringify({
    access_token: 't', refresh_token: 'r', token_type: 'bearer', expires_in: 3600,
    expires_at: Math.floor(Date.now() / 1000) + 10 * 365 * 86400, user: { id: 'u1', aud: 'authenticated' },
  }));
  vi.stubEnv('VITE_SUPABASE_URL', 'https://fake.supabase.co');
  vi.stubEnv('VITE_SUPABASE_ANON_KEY', 'anon');
  vi.stubEnv('VITE_LOCAL_FIRST_ALL', 'off');
  globalThis.fetch = fetchImpl;
  mode = await import('./mode.js');
  outbox = await import('./outbox.js');
  eng = await import('./syncEngine.js');
  hook = await import('./hookAdapter.js');
  saleWrite = await import('../saleWrite.js');
  salesStore = await import('../salesStore.js');
  waiting = await import('../waitingInvoice.js');
});

afterAll(() => {
  eng?.stopSync();
  dom?.cleanup();
  vi.unstubAllEnvs();
});

beforeEach(async () => {
  eng.stopSync();
  refuse = null; dropAfter = false; nextNo = 41;
  setOnline(true);
  mode.resetLocalFirst();
  outbox.setActiveOwner(null);
  const cache = await import('./cache.js');
  await cache.clearAll();
  for (const op of await outbox.allOps()) await outbox.removeOp(op.opId);
  for (const k of Object.keys(pg.db)) delete pg.db[k];
  pg.reset();
  outbox.setActiveOwner(DEMO_ID);
  mode.ensureLocalFirstFor(DEMO_ID);
});

describe('New invoice, device first: saved on the device', () => {
  it('queues the bill first, online too; nothing is sent and no invoice write is queued', async () => {
    const out = await newInvoice('S-1');
    expect(out.kind).toBe('queued');
    expect((await outbox.allOps()).map((o) => o.table)).toEqual(['process_sale']);
    expect(sent()).toEqual([]);
    expect(pg.requests.some((r) => r.table === 'invoices' && r.method !== 'GET')).toBe(false);
  });

  it('an ordinary web shop is NOT queued: the server is asked first, as before', async () => {
    mode.ensureLocalFirstFor(OTHER);
    const p = rpcParams('S-WEB');
    const out = await saleWrite.sendSale(deps(), { id: 'S-WEB', rpcParams: p, saleOps: [{ table: 'process_sale', type: 'rpc', payload: p }] });
    expect(out.kind).toBe('sent');
    expect(sent()).toEqual(['S-WEB']);
    expect(await outbox.allOps()).toEqual([]);
    expect(pg.db.invoices.map((i) => i.invoice_number)).toEqual(['INV-0042']);
  });
});

describe('New invoice, device first: shows in Invoices at once', () => {
  it('shows it waiting, with no number, online, beside the server\'s invoices', async () => {
    pg.db.invoices = [{ ...OLD }];
    await newInvoice('S-2');
    const store = openInvoices();
    await store.loadAll();
    // The revalidate (server without it) must not take it off the screen.
    // INV-OLD is only on the server: once it shows, that answer has landed.
    await vi.waitFor(() => expect(inv(store, 'INV-OLD')).toBeTruthy(), { timeout: 4000 });
    expect(invIds(store)).toEqual(['INV-OLD', 'INV-S-2']);
    expect(waiting.isWaitingInvoice(inv(store, 'INV-S-2'))).toBe(true);
    expect(inv(store, 'INV-S-2').invoice_number).toBeNull();
    expect(waiting.isWaitingInvoice(inv(store, 'INV-OLD'))).toBe(false);
  });

  it('survives a reload while offline', async () => {
    setOnline(false);
    await newInvoice('S-3');
    const store = openInvoices();
    await store.loadAll();
    expect(invIds(store)).toEqual(['INV-S-3']);
  });

  it('a walk-in bill gets no waiting invoice (the server writes none)', async () => {
    await newInvoice('S-WALK', { shop: null });
    const store = openInvoices();
    await store.loadAll();
    expect(invIds(store)).toEqual([]);
  });
});

describe('New invoice, device first: sent by the sync engine', () => {
  it('Sync now sends it ONCE; the list then shows the server\'s invoice and number, once', async () => {
    pg.db.invoices = [{ ...OLD }];
    await newInvoice('S-4');
    await eng.syncNow();
    expect(sent()).toEqual(['S-4']);
    expect(await outbox.allOps()).toEqual([]);
    await eng.syncNow();                       // nothing left to send
    expect(sent()).toEqual(['S-4']);
    const store = openInvoices();
    await store.loadAll();
    await vi.waitFor(() => expect(inv(store, 'INV-S-4')?.invoice_number).toBe('INV-0042'));
    expect(store.state.invoices.filter((i) => i.id === 'INV-S-4')).toHaveLength(1);
    expect(waiting.isWaitingInvoice(inv(store, 'INV-S-4'))).toBe(false);
    expect(pg.db.invoices.filter((i) => i.sale_id === 'S-4')).toHaveLength(1);
  });

  it('a refusal keeps the bill queued, with the server\'s reason, and the invoice still waiting', async () => {
    await newInvoice('S-5');
    refuse = 'insufficient stock for P1';
    const warn = vi.spyOn(console, 'warn').mockImplementation(() => {});
    await eng.syncNow();
    warn.mockRestore();
    const [op] = await outbox.allOps();
    expect(op.table).toBe('process_sale');
    expect(op.lastError).toContain('insufficient stock for P1');
    expect(pg.db.invoices || []).toEqual([]);
    const store = openInvoices();
    await store.loadAll();
    await new Promise((r) => setTimeout(r, 20));
    expect(waiting.isWaitingInvoice(inv(store, 'INV-S-5'))).toBe(true);
  });

  it('a lost answer keeps the item; the resend writes no second invoice and takes no second number', async () => {
    await newInvoice('S-6');
    dropAfter = true;
    const warn = vi.spyOn(console, 'warn').mockImplementation(() => {});
    await eng.syncNow();
    warn.mockRestore();
    expect((await outbox.allOps()).map((o) => o.table)).toEqual(['process_sale']);   // kept
    dropAfter = false;
    await eng.syncNow();
    expect(await outbox.allOps()).toEqual([]);
    expect(pg.db.sales.filter((s) => s.id === 'S-6')).toHaveLength(1);
    expect(pg.db.invoices.filter((i) => i.sale_id === 'S-6').map((i) => i.invoice_number)).toEqual(['INV-0042']);
  });
});
