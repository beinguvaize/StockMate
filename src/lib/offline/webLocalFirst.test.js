import 'fake-indexeddb/auto';
import { describe, it, expect, vi, beforeAll, beforeEach, afterAll } from 'vitest';
import { createClient } from '@supabase/supabase-js';
import { installMiniDom } from '../../test/miniDom.js';
import { fakePostgrest } from '../fakePostgrest.testutil.js';

/**
 * A web shop with local-first saving on (mode.js BUILT_IN_TENANTS): a sale
 * saved while offline must reach the server, and must show in History while
 * it waits, once and only once.
 * ==========================================================================
 *
 * Runs the REAL outbox, cache, hookAdapter, sync engine and sales store on a
 * browser (not Electron) user agent, against an in-memory PostgREST.
 *
 *   - the sale is queued first (as desktop), not sent first
 *   - coming back online sends it (startSync's online listener)
 *   - Sync now sends it
 *   - after a reload: nothing is sent until a shop is signed in (the owner),
 *     and the sign-in decision for this shop now takes the local-first path
 *     (localFirstFor), which is what sets the owner and syncs
 *   - a refusal keeps the op, with the server's reason, counted as waiting
 *   - History shows the waiting sale, survives a reload, and shows it once
 *     after it has synced
 */

const DEMO_ID = '3d666d92-f5b4-44c3-a811-270557ad2fc6';
const OTHER = 'shop-not-in-rollout';

let refuse = null;   // set to a message to make process_sale answer 400
const pg = fakePostgrest({}, {
  rpc: {
    process_sale: (body, db) => {
      (db.sales ||= []).push({
        id: body.p_id, tenant_id: body.p_tenant_id, totalAmount: String(body.p_total_amount ?? 0),
        created_at: '2026-12-11T10:00:00Z', updated_at: '2026-12-11T10:00:00Z', deleted_at: null, items: [],
      });
      return { ok: true };
    },
  },
});
const fetchImpl = async (input, init = {}) => {
  const u = String(typeof input === 'string' ? input : input.url);
  // No network while the browser says offline, as a real fetch.
  if (globalThis.navigator.onLine === false) throw new TypeError('Failed to fetch');
  if (refuse && u.includes('/rest/v1/rpc/process_sale')) {
    pg.requests.push({ method: 'POST', table: 'rpc/process_sale', params: {}, entries: [], url: u, refused: true });
    return new Response(JSON.stringify({ message: refuse }), { status: 400, headers: { 'content-type': 'application/json' } });
  }
  return pg.fetch(input, init);
};

let dom; let mode; let outbox; let eng; let hook; let saleWrite; let salesStore;

const setOnline = (v) => { globalThis.navigator.onLine = v; };
const sentSales = () => pg.requests.filter((r) => r.table === 'rpc/process_sale' && !r.refused).map((r) => r.body?.p_id);

async function loadModules() {
  mode = await import('./mode.js');
  outbox = await import('./outbox.js');
  eng = await import('./syncEngine.js');
  hook = await import('./hookAdapter.js');
  saleWrite = await import('../saleWrite.js');
  salesStore = await import('../salesStore.js');
}

/** What useSales.placeSale now hands sendSale on this install. */
const deps = () => ({
  isElectron: () => hook.isElectron() || mode.localFirstEnabled(),
  queueFirst: hook.queueFirst,
  queueAfterTransportFailure: hook.queueAfterTransportFailure,
  restRpc: async (fn, p) => {
    const { restRpc } = await import('../supabase.js');
    return restRpc(fn, p);
  },
  isOfflineError: hook.isOfflineError,
});

const rpcParams = (id) => ({ p_id: id, p_tenant_id: DEMO_ID, p_total_amount: 250, p_items: [] });

async function saleOffline(id) {
  setOnline(false);
  const out = await saleWrite.sendSale(deps(), { id, rpcParams: rpcParams(id), saleOps: [{ table: 'process_sale', type: 'rpc', payload: rpcParams(id) }] });
  // As useSales does for a queued sale: the optimistic row in the device copy.
  await hook.upsertCachedRow('sales', {
    id, tenant_id: DEMO_ID, totalAmount: 250, items: [], created_at: '2026-12-11T09:00:00Z', date: '2026-12-11',
  });
  return out;
}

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
  // These pin the listed-shops rule; 'every web shop' is pinned in mode.test.js.
  vi.stubEnv('VITE_LOCAL_FIRST_ALL', 'off');
  globalThis.fetch = fetchImpl;
  await loadModules();
});

afterAll(() => {
  eng?.stopSync();
  dom?.cleanup();
  vi.unstubAllEnvs();
});

beforeEach(async () => {
  eng.stopSync();
  refuse = null;
  setOnline(true);
  mode.resetLocalFirst();
  outbox.setActiveOwner(null);
  const cache = await import('./cache.js');
  await cache.clearAll();
  for (const op of await outbox.allOps()) await outbox.removeOp(op.opId);
  for (const k of Object.keys(pg.db)) delete pg.db[k];
  pg.reset();
  // The shop signed in and resolved, as AuthContext + TenantProvider do.
  outbox.setActiveOwner(DEMO_ID);
  mode.ensureLocalFirstFor(DEMO_ID);
});

describe('web local-first: the gate', () => {
  it('is on for the demo shop only; ordinary web shops stay off', () => {
    expect(mode.isElectron()).toBe(false);
    expect(mode.localFirstFor(DEMO_ID)).toBe(true);
    expect(mode.localFirstFor(OTHER)).toBe(false);
    expect(mode.localFirstFor(null)).toBe(false);
  });

  it('a sale offline is queued on the device (not "Not saved", nothing sent)', async () => {
    const out = await saleOffline('S-OFF-1');
    expect(out.kind).toBe('queued');
    expect((await outbox.allOps()).map((o) => [o.table, o.tenantId])).toEqual([['process_sale', DEMO_ID]]);
    expect(sentSales()).toEqual([]);
  });

  it('an ordinary web shop is NOT queued first: the server is asked, as before', async () => {
    mode.ensureLocalFirstFor(OTHER);
    const out = await saleWrite.sendSale(deps(), { id: 'S-WEB', rpcParams: rpcParams('S-WEB'), saleOps: [{ table: 'process_sale', type: 'rpc', payload: rpcParams('S-WEB') }] });
    expect(out.kind).toBe('sent');
    expect(sentSales()).toEqual(['S-WEB']);
    expect(await outbox.allOps()).toEqual([]);
  });
});

describe('web local-first: a sale saved offline is sent', () => {
  it('(a) when the browser comes back online (startSync listens for it)', async () => {
    await saleOffline('S-OFF-A');
    eng.startSync(() => {}, { intervalMs: 0 });
    await vi.waitFor(async () => expect(eng.getSyncing()).toBe(false));
    expect(sentSales()).toEqual([]);           // still offline: nothing went
    setOnline(true);
    window.dispatchEvent({ type: 'online' });
    await vi.waitFor(async () => expect(await outbox.allOps()).toEqual([]));
    expect(sentSales()).toEqual(['S-OFF-A']);
  });

  it('(b) when Sync now is pressed', async () => {
    await saleOffline('S-OFF-B');
    setOnline(true);
    const ts = await eng.syncNow();
    expect(ts).toBeTruthy();
    expect(sentSales()).toEqual(['S-OFF-B']);
    expect(await outbox.allOps()).toEqual([]);
  });

  it('after a reload: held until the shop signs in, then sent', async () => {
    await saleOffline('S-OFF-R');
    // A reload: module state is gone (no owner, local-first not configured),
    // the device copy and the outbox are still there.
    mode.resetLocalFirst();
    outbox.setActiveOwner(null);
    setOnline(true);
    const before = await eng.pushOutbox();
    expect(before).toEqual({ sent: 0, skipped: 1 });   // no shop signed in: kept, not sent
    expect(sentSales()).toEqual([]);
    // Sign-in (AuthContext prepareShopForSignIn) runs before the tenant is
    // resolved: localFirstEnabled() is still the "no shop" answer on the web,
    // which is why it now also asks localFirstFor(the profile's shop).
    expect(mode.localFirstEnabled()).toBe(false);
    expect(mode.localFirstFor(DEMO_ID)).toBe(true);
    outbox.setActiveOwner(DEMO_ID);                    // what that path does
    await eng.syncNow();                               // ...then it syncs
    expect(sentSales()).toEqual(['S-OFF-R']);
  });

  it('a refusal keeps the op, with the server\'s reason, counted as waiting', async () => {
    await saleOffline('S-OFF-X');
    setOnline(true);
    refuse = 'insufficient stock for P1';
    const warn = vi.spyOn(console, 'warn').mockImplementation(() => {});
    await eng.syncNow();
    const [op] = await outbox.allOps();
    expect(op.lastError).toContain('insufficient stock for P1');
    expect(op.status).toBe('PENDING');
    expect(op.attempts).toBe(1);
    expect(warn.mock.calls.some((c) => String(c[0]).includes('push failed'))).toBe(true);
    warn.mockRestore();
    const sum = await outbox.outboxSummary();
    expect(sum.mine).toBe(1);
    expect(sum.mineBills).toBe(1);
  });
});

describe('web local-first: History shows a waiting sale', () => {
  const client = () => createClient('https://fake.supabase.co', 'anon', {
    global: { fetch: fetchImpl }, auth: { persistSession: false, autoRefreshToken: false },
  });
  const openHistory = () => {
    const store = salesStore.createSalesStore({
      client: client(), tenantId: DEMO_ID, electron: true,   // useSales: isElectron() || localFirstEnabled()
      readCacheThenRevalidate: hook.readCacheThenRevalidate,
      cache: { put: hook.upsertCachedRows, remove: hook.removeCachedRows },
      today: () => '2026-12-11',
    });
    store.subscribe(() => {});
    return store;
  };
  const ids = (store) => store.state.sales.map((s) => s.id);
  const SERVER = {
    id: 'S-OLD', tenant_id: DEMO_ID, totalAmount: '100', created_at: '2026-12-10T10:00:00Z',
    updated_at: '2026-12-10T10:00:00Z', deleted_at: null, items: [],
  };

  it('shows it while waiting, online, alongside the server\'s rows', async () => {
    pg.db.sales = [{ ...SERVER }];
    await saleOffline('S-WAIT');
    setOnline(true);
    const store = openHistory();
    await store.loadAll();
    await vi.waitFor(() => expect(ids(store).sort()).toEqual(['S-OLD', 'S-WAIT']));
  });

  it('survives a reload while still offline', async () => {
    await saleOffline('S-WAIT');
    // reload: a brand-new store reads the device copy
    const store = openHistory();
    await store.loadAll();
    expect(ids(store)).toEqual(['S-WAIT']);
  });

  it('shows it ONCE after it syncs', async () => {
    pg.db.sales = [{ ...SERVER }];
    await saleOffline('S-WAIT');
    setOnline(true);
    await eng.syncNow();
    expect(await outbox.allOps()).toEqual([]);
    const store = openHistory();
    await store.loadAll();
    await vi.waitFor(() => expect(pg.requests.some((r) => r.method === 'GET' && r.table === 'sales')).toBe(true));
    await new Promise((r) => setTimeout(r, 20));
    expect(ids(store).filter((x) => x === 'S-WAIT')).toHaveLength(1);
    expect(ids(store).sort()).toEqual(['S-OLD', 'S-WAIT']);
  });
});
