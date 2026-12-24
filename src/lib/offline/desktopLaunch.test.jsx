import React from 'react';
import 'fake-indexeddb/auto';
import { describe, it, expect, vi, beforeAll, beforeEach, afterAll, afterEach } from 'vitest';
import { installMiniDom } from '../../test/miniDom.js';
import { fakePostgrest } from '../fakePostgrest.testutil.js';

/**
 * A desktop launch, counted on the wire.
 * ==========================================================================
 *
 * What the desktop app does when it starts, run for real against a fake
 * PostgREST and a fake IndexedDB:
 *
 *   - the Dashboard mounts, and its data hooks read their tables
 *     (hookAdapter's desktop path: local copy first, then the server);
 *   - the sync loop's first cycle (OfflineContext -> startSync) and the
 *     sign-in sync (AuthContext -> syncNow) arrive together;
 *   - on the first launch only, BulkSyncSplash runs bulkSync.
 *
 * Measured with this file on the code before the fix, same data:
 *   first launch   134 requests -> 62. Every synced table was read whole by
 *                  the delta pull from 1970 AND by bulkSync (the Dashboard's
 *                  tables a third time, by the screen): 65 delta reads from
 *                  1970 (two passes; empty tables keep no watermark) -> 0.
 *   later launch   97 requests -> 61: two delta passes, one per sync call
 *                  (72 reads) -> one (36), run once the shop is signed in.
 *
 * Then the online-only tables left the sync (tiers.js neverStored): 36 synced
 * tables -> 29. First launch 62 -> 55, later launch 61 -> 54, a periodic
 * cycle 36 -> 29 requests. Every delta read now also carries the shop.
 *
 * Then "needs internet": movement_log and payroll left the sync (29 synced
 * tables -> 27), the delta pull stopped asking for account_transactions,
 * which has no updated_at and failed every cycle (27 -> 26 delta reads,
 * tiers.js NO_DELTA), and the Dashboard stopped reading the Day Book for a
 * cash fallback (one screen read fewer). First launch 55 -> 52 (bulk 29 ->
 * 27, screen 26 -> 25), later launch 54 -> 50 (deltas 29 -> 26, screen 25 ->
 * 24), a periodic cycle 29 -> 26 requests.
 */

// These tests wait on real timers (settle() polls until the wire is quiet) and
// the first launch runs ~125 requests through a real IndexedDB. On a loaded
// machine (the whole suite in parallel, a CI runner) that can pass vitest's 5s
// default; the test then fails mid-flight and its still-running pulls leak into
// the next test. Time is not what these tests check.
vi.setConfig({ testTimeout: 60_000, hookTimeout: 60_000 });

const T = 'shop-a';
const NOW = new Date('2026-11-29T12:00:00+05:30');
const ts = (n) => new Date(NOW.getTime() - n * 86400000).toISOString();
const rows = (prefix, n, extra = {}) => Array.from({ length: n }, (_, i) => ({
  id: `${prefix}${String(i).padStart(4, '0')}`, tenant_id: T, updated_at: ts(i % 30), created_at: ts(i % 30), deleted_at: null, ...extra,
}));

const pg = fakePostgrest({
  sales: rows('SAL', 50, { totalAmount: '100', paidAmount: '100', date: ts(1).slice(0, 10) }),
  clients: rows('C', 5, { name: 'C' }),
  products: rows('P', 20, { name: 'Item', stock: '3' }),
  inventory_balances: rows('B', 20, { quantity: '3' }),
  account_transactions: rows('AT', 30, { amount: '1' }),
  movement_log: rows('M', 10),
  expenses: rows('E', 10, { amount: '5', date: ts(1).slice(0, 10) }),
}, { rpc: {}, latencyMs: 5 });

let dom; let act; let root; let Dashboard; let MemoryRouter; let eng; let cache; let outbox;

beforeAll(async () => {
  vi.useFakeTimers({ toFake: ['Date'] });
  vi.setSystemTime(NOW);
  dom = installMiniDom();
  Object.defineProperty(globalThis, 'navigator', {
    value: { userAgent: 'Electron/30.0', platform: 'node', onLine: true, language: 'en' }, configurable: true, writable: true,
  });
  // The preload bridge: what AppLayout checks before it mounts the splash.
  globalThis.electron = { isElectron: true };
  globalThis.matchMedia = (q) => ({ matches: String(q).includes('reduce'), addListener() {}, removeListener() {}, addEventListener() {}, removeEventListener() {} });
  localStorage.setItem('sm-auth-token', JSON.stringify({
    access_token: 't', refresh_token: 'r', token_type: 'bearer', expires_in: 3600,
    expires_at: Math.floor(NOW.getTime() / 1000) + 10 * 365 * 86400, user: { id: 'u1', aud: 'authenticated' },
  }));
  vi.stubEnv('VITE_SUPABASE_URL', 'https://fake.supabase.co');
  vi.stubEnv('VITE_SUPABASE_ANON_KEY', 'anon');
  globalThis.fetch = pg.fetch;
  globalThis.React = React;
  vi.doMock('../../context/TenantContext', () => ({
    useTenant: () => ({ currentTenantId: T, currentTenant: { id: T, name: 'Shop A', plan: 'PRO' }, businessProfile: { currencySymbol: '₹' } }),
  }));
  vi.doMock('../../context/AuthContext', () => ({ useAuth: () => ({ currentUser: { id: 'u1', roles: ['TENANT_ADMIN'] }, isOwner: true }) }));
  vi.doMock('../../context/NotificationContext', () => ({ useNotifications: () => ({ addNotification: () => {}, notifications: [] }) }));
  vi.doMock('../realtime', () => ({ realtimeEnabled: () => false, default: () => false, LIVE_SURFACES: [] }));
  // What is below the fold is asked for once the top has answered, or after two
  // seconds on the clock. The top never answers here (no kpi rpc), so whether a
  // launch included those three reads depended on how busy the computer was.
  // This launch does not reach them, however long it takes.
  vi.doMock('../../hooks/useDashboardReads', async (original) => ({ ...await original(), useAfterFirstFigures: () => false }));
  vi.doMock('../../components/AppLayout', () => ({ DashboardQuickActions: () => null }));
  vi.doMock('recharts', () => {
    const none = () => null; const pass = ({ children }) => React.createElement(React.Fragment, null, children);
    return { ResponsiveContainer: pass, BarChart: none, AreaChart: none, LineChart: none, PieChart: none, Pie: none, Bar: none, Area: none, Line: none, XAxis: none, YAxis: none, CartesianGrid: none, Tooltip: none, Legend: none, Cell: none };
  });
  ({ act } = await import('react'));
  const { createRoot } = await import('react-dom/client');
  ({ MemoryRouter } = await import('react-router-dom'));
  ({ default: Dashboard } = await import('../../pages/Dashboard.jsx'));
  eng = await import('./syncEngine.js');
  cache = await import('./cache.js');
  outbox = await import('./outbox.js');
  root = createRoot(dom.container);
});

afterAll(() => {
  try { act(() => root?.unmount()); } catch (_) { /* gone */ }
  dom?.cleanup();
  delete globalThis.electron;
  vi.unstubAllEnvs();
  vi.useRealTimers();
});

// Nothing may outlive its test: no sync loop, the real fetch back in place
// (a test that swapped it restores it in a finally, but a failed expect before
// that must not leave the next test a broken one), nobody signed in.
afterEach(() => {
  eng.stopSync();
  globalThis.fetch = pg.fetch;
  outbox.setActiveOwner(null);
});

async function settle() {
  let last = -1; let quiet = 0;
  for (let i = 0; i < 400 && quiet < 6; i++) {
    await act(async () => { await new Promise((r) => setTimeout(r, 25)); });
    if (pg.requests.length === last) quiet += 1; else { quiet = 0; last = pg.requests.length; }
  }
}

const has = (r, k, pred) => r.entries.some(([key, v]) => key === k && pred(v));
const isDelta = (r) => r.method === 'GET' && has(r, 'updated_at', (v) => v.startsWith('gt.'));
/** The first cycle is in its pull: past its push, with a (held) delta read out. */
const pulling = async () => { while (!pg.requests.some(isDelta)) await new Promise((r) => setTimeout(r, 5)); };
const isDeltaFrom1970 = (r) => r.method === 'GET' && has(r, 'updated_at', (v) => v.startsWith('gt.1970'));
// bulkSync's shape: the tenant, id order, a page -- and no other filter.
const isBulk = (r) => r.method === 'GET' && has(r, 'order', (v) => v === 'id.asc') && has(r, 'tenant_id', () => true)
  && r.entries.every(([k]) => ['select', 'order', 'offset', 'limit', 'tenant_id'].includes(k));
/** Requests that brought `table`'s rows down (anything but an empty answer). */
const rowReads = (table) => pg.requests.filter((r) => r.method === 'GET' && r.table === table && r.bytes > 2).length;

/**
 * What the SCREEN asked for: everything that is neither bulkSync's read nor a
 * delta read. The Dashboard reads its own tables from the local copy while
 * bulkSync is filling it, and a second read of a table (clients, the sales
 * behind the recent list) happens or not depending on which side got there
 * first. Seen once in ~25 runs under load: 56 requests instead of 55, the
 * extra one a second `clients` read. That is the screen's own timing, not the
 * sync's, so the sync's requests are counted exactly and the screen's within
 * the band it moves in.
 */
const screenReads = (reqs) => reqs.filter((r) => !isBulk(r) && !isDelta(r));

/** A launch: the screen, the sync loop's first cycle and the sign-in sync, and the splash when due. */
async function launch({ withSplash }) {
  pg.reset();
  await act(async () => { root.render(null); });
  await act(async () => { root.render(<MemoryRouter><Dashboard /></MemoryRouter>); });
  // A restored session: the owner lives in memory only, so nobody is signed
  // in when the sync loop's first cycle starts (OfflineContext mounts first).
  outbox.setActiveOwner(null);
  const loop = eng.syncNow();       // OfflineContext: startSync's immediate run
  await new Promise((r) => setTimeout(r, 10));
  outbox.setActiveOwner(T);         // AuthContext: prepareShopForSignIn ...
  const signIn = eng.syncNow();     // ... then its own syncNow
  const splash = withSplash && !(await eng.isBulkSyncDone()) ? eng.bulkSync(T) : null;
  await settle();
  const bulk = splash ? await splash : null;
  await loop; await signIn;
  await settle();
  return { reqs: pg.requests.slice(), bulk };
}

describe('a desktop launch, counted', () => {
  it('first launch: the delta pull waits for the one-time download instead of racing it', async () => {
    const { reqs, bulk } = await launch({ withSplash: true });
    console.log(`[desktop] first launch: ${reqs.length} requests, ${reqs.filter(isDeltaFrom1970).length} delta reads from 1970, ${reqs.filter(isBulk).length} bulk reads`);
    expect(bulk.errors).toEqual([]);
    expect(reqs.filter(isDeltaFrom1970)).toHaveLength(0);   // was 36
    expect(reqs.filter(isDelta)).toHaveLength(0);
    // 27 bulk reads + the screen's own (25 usually, one or two more when its
    // tables are re-read after the download lands). Was 62 in all, then 55
    // (29 + 26): the Day Book read for the cash fallback is gone.
    expect(screenReads(reqs).length).toBeGreaterThanOrEqual(25);
    expect(screenReads(reqs).length).toBeLessThanOrEqual(27);
    expect(screenReads(reqs).some((r) => r.table === 'day_book')).toBe(false);
    // bulkSync: each synced table once (every one is under a page here).
    expect(reqs.filter(isBulk)).toHaveLength(eng.SYNCED_TABLES.length);
    expect(eng.SYNCED_TABLES).toHaveLength(27);                // was 29: movement_log, payroll left
    // A table the Dashboard reads comes down twice (the download and the
    // screen), a table it does not read once. Both were one more.
    expect(rowReads('products')).toBe(2);
    // movement_log is not downloaded any more (it was once, by bulkSync). The
    // Dashboard reads it from the server for Stock turnover, below the fold,
    // which this launch does not reach.
    expect(reqs.filter((r) => isBulk(r) && r.table === 'movement_log')).toHaveLength(0);
    expect(rowReads('movement_log')).toBe(0);
    expect(reqs.filter((r) => r.table === 'payroll')).toHaveLength(0);
    expect(await eng.isBulkSyncDone()).toBe(true);
  });

  it('later launch: one delta pass, not one per sync call, and it brings nothing that is already here', async () => {
    const { reqs } = await launch({ withSplash: true });
    const deltas = reqs.filter(isDelta);
    console.log(`[desktop] later launch: ${reqs.length} requests, ${deltas.length} delta reads`);
    expect(reqs.filter(isBulk)).toHaveLength(0);
    expect(deltas).toHaveLength(eng.DELTA_TABLES.length);    // was 2 x 36, then 29
    expect(eng.DELTA_TABLES).toHaveLength(26);                 // 27 synced, less the ledger (no updated_at)
    expect(deltas.some((r) => r.table === 'account_transactions')).toBe(false);
    // 26 delta reads + the screen's own (24 usually, up to two more). Was 61, then 54.
    expect(screenReads(reqs).length).toBeGreaterThanOrEqual(24);
    expect(screenReads(reqs).length).toBeLessThanOrEqual(26);
    expect(deltas.every((r) => has(r, 'tenant_id', (v) => v === `eq.${T}`))).toBe(true);
    expect(deltas.every((r) => r.bytes <= 2)).toBe(true);     // nothing new on the server
    // The screen still reads its own tables: that read is its reconcile.
    expect(rowReads('products')).toBe(1);
  });

  it('a periodic cycle is one delta pass with nothing in it', async () => {
    outbox.setActiveOwner(T);
    pg.reset();
    await eng.syncNow();
    expect(pg.requests).toHaveLength(eng.DELTA_TABLES.length);   // 26, was 29
    expect(pg.requests.every((r) => isDelta(r) && r.bytes <= 2)).toBe(true);
  });

  it('a write from this computer still gets its fresh read: a follow-up that sent something pulls again', async () => {
    outbox.setActiveOwner('owner-1');
    pg.reset();
    // Hold the first cycle in its pull, queue a write meanwhile, ask again.
    const release = pg.hold((r) => isDelta(r));
    const first = eng.syncNow();
    await pulling();
    await outbox.enqueue({ table: 'expenses', type: 'insert', payload: { id: 'E-NEW', tenant_id: T, amount: '9' } });
    const second = eng.syncNow();
    release();
    await first; await second;
    expect(pg.requests.filter((r) => r.method === 'POST' && r.table === 'expenses')).toHaveLength(1);
    expect(pg.requests.filter(isDelta)).toHaveLength(2 * eng.DELTA_TABLES.length);
    expect(await outbox.allOps()).toEqual([]);
    outbox.setActiveOwner(null);
  });

  it('signed out when the first pull starts, signed in mid-cycle, follow-up sends nothing: the follow-up pulls', async () => {
    outbox.setActiveOwner(null);
    pg.reset();
    // Who was signed in when each delta read left.
    const askedAs = [];
    const real = globalThis.fetch;
    globalThis.fetch = (input, init) => {
      if (/updated_at=gt\./.test(String(typeof input === 'string' ? input : input.url))) askedAs.push(outbox.getActiveOwner());
      return real(input, init);
    };
    try {
      const release = pg.hold(() => true);    // hold whatever the first cycle asks
      const first = eng.syncNow();
      await new Promise((r) => setTimeout(r, 20));
      outbox.setActiveOwner(T);
      const second = eng.syncNow();
      release();
      await first; await second;
    } finally {
      globalThis.fetch = real;
    }
    // The signed-in shop got its pull: every delta read was asked as it.
    expect(askedAs).toHaveLength(eng.DELTA_TABLES.length);
    expect(askedAs.every((o) => o === T)).toBe(true);
  });

  it('a pull that started as one shop and ended as another does not stand in for the follow-up', async () => {
    outbox.setActiveOwner('owner-A');
    pg.reset();
    let switched = false;
    const release = pg.hold((r) => isDelta(r));
    const first = eng.syncNow();
    await pulling();
    outbox.setActiveOwner('owner-B'); switched = true;
    const second = eng.syncNow();
    release();
    await first; await second;
    expect(switched).toBe(true);
    expect(pg.requests.filter(isDelta)).toHaveLength(2 * eng.DELTA_TABLES.length);
  });

  it('same shop throughout, follow-up sends nothing: the follow-up does not pull again', async () => {
    outbox.setActiveOwner(T);
    pg.reset();
    const release = pg.hold((r) => isDelta(r));
    const first = eng.syncNow();
    await pulling();
    const second = eng.syncNow();
    release();
    await first; await second;
    expect(pg.requests.filter(isDelta)).toHaveLength(eng.DELTA_TABLES.length);
  });

  it('pushOutbox counts what it sent', async () => {
    outbox.setActiveOwner('owner-1');
    await outbox.enqueue({ table: 'expenses', type: 'insert', payload: { id: 'E-NEW-2', tenant_id: T, amount: '9' } });
    expect(await eng.pushOutbox()).toEqual({ sent: 1, skipped: 0 });
    outbox.setActiveOwner(null);
  });
});

describe('bulkSync watermarks', () => {
  // 1500 rows in id order, newest first: page 2 holds the oldest rows.
  const big = Array.from({ length: 1500 }, (_, i) => ({
    id: `ML${String(i).padStart(5, '0')}`, tenant_id: T, deleted_at: null,
    updated_at: new Date(NOW.getTime() - i * 60000).toISOString(),
  }));
  const newest = big[0].updated_at;
  // The Dashboard is still mounted from the launch tests: its late reads and
  // revalidations would land in these tests' request lists. Take it down and
  // let what it already started finish.
  beforeAll(async () => {
    await act(async () => { root.render(null); });
    await settle();
  });
  beforeEach(() => outbox.setActiveOwner(T));

  it('ends on the newest row of the whole table, so the next delta pull brings nothing again', async () => {
    await cache.clearAll();
    pg.db.vehicles = big.map((r) => ({ ...r }));
    pg.reset();
    const res = await eng.bulkSync(T);
    expect(res.errors).toEqual([]);
    expect(pg.requests.filter((r) => r.table === 'vehicles')).toHaveLength(2);
    expect(await cache.getMeta('lastSync:vehicles')).toBe(newest);   // was page 2's newest
    pg.reset();
    await eng.pullDeltas();
    const again = pg.requests.filter((r) => r.table === 'vehicles');
    expect(again).toHaveLength(1);
    expect(again[0].bytes).toBe(2);                                       // was 1000 rows re-read
  });

  it('a table that fails part-way is reported and keeps no watermark', async () => {
    await cache.clearAll();
    pg.db.vehicles = big.map((r) => ({ ...r }));
    const real = globalThis.fetch;
    globalThis.fetch = async (input, init) => {
      const u = String(typeof input === 'string' ? input : input.url);
      if (u.includes('/vehicles?') && u.includes('offset=1000')) throw new TypeError('Failed to fetch');
      return real(input, init);
    };
    try {
      const res = await eng.bulkSync(T);
      expect(res.errors.map((e) => e.table)).toEqual(['vehicles']);   // was silently "done"
      expect(await cache.getMeta('lastSync:vehicles')).toBeUndefined();
      // So the delta pull reads it from the start, and gets what page 2 missed.
      pg.reset();
      await eng.pullDeltas();
      const pull = pg.requests.find((r) => r.table === 'vehicles' && isDelta(r));
      expect(pull).toBeDefined();
      expect(pull.entries).toContainEqual(['updated_at', 'gt.1970-01-01T00:00:00.000Z']);
    } finally {
      globalThis.fetch = real;
    }
  });
});
