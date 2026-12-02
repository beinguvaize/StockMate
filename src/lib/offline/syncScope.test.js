import 'fake-indexeddb/auto';
import { describe, it, expect, vi, beforeAll, beforeEach, afterAll } from 'vitest';
import { installMiniDom } from '../../test/miniDom.js';
import { fakePostgrest } from '../fakePostgrest.testutil.js';

/**
 * What the desktop sync downloads and keeps, and for which shop.
 * ==========================================================================
 *
 *   - Every delta read is filtered to the shop signed in now, and a row of
 *     another shop that comes back anyway is never stored or read.
 *   - Online-only tables (tiers.js neverStored) are never asked for by the
 *     sync and never written to the computer, whoever tries.
 *   - The one-time tidy removes other shops' rows and online-only rows from
 *     the CACHE and leaves the outbox exactly as it was.
 *   - More than one page of changes, including a block that shares one
 *     updated_at, all arrives.
 */

const A = 'shop-a';
const B = 'shop-b';
const NOW = new Date('2026-11-29T12:00:00+05:30');
const ts = (n) => new Date(NOW.getTime() - n * 60000).toISOString();
const row = (id, tenant, n = 1, extra = {}) => ({ id, tenant_id: tenant, updated_at: ts(n), deleted_at: null, ...extra });

const pg = fakePostgrest({}, { rpc: {}, latencyMs: 0 });

let dom; let eng; let cache; let outbox; let tiers; let hook;

beforeAll(async () => {
  dom = installMiniDom();
  Object.defineProperty(globalThis, 'navigator', {
    value: { userAgent: 'Electron/30.0', platform: 'node', onLine: true, language: 'en' }, configurable: true, writable: true,
  });
  localStorage.setItem('sm-auth-token', JSON.stringify({
    access_token: 't', refresh_token: 'r', token_type: 'bearer', expires_in: 3600,
    expires_at: Math.floor(NOW.getTime() / 1000) + 10 * 365 * 86400, user: { id: 'u1', aud: 'authenticated' },
  }));
  vi.stubEnv('VITE_SUPABASE_URL', 'https://fake.supabase.co');
  vi.stubEnv('VITE_SUPABASE_ANON_KEY', 'anon');
  globalThis.fetch = pg.fetch;
  eng = await import('./syncEngine.js');
  cache = await import('./cache.js');
  outbox = await import('./outbox.js');
  tiers = await import('./tiers.js');
  hook = await import('./hookAdapter.js');
});

afterAll(() => {
  dom?.cleanup();
  vi.unstubAllEnvs();
});

beforeEach(async () => {
  outbox.setActiveOwner(null);
  await cache.clearAll();
  for (const op of await outbox.allOps()) await outbox.removeOp(op.opId);
  for (const k of Object.keys(pg.db)) delete pg.db[k];
  pg.opts.ignoreTenantFilter = false;
  pg.reset();
});

const NEVER = () => tiers.ONLINE_ONLY.filter((t) => tiers.neverStored(t));
const has = (r, k, pred) => r.entries.some(([key, v]) => key === k && pred(v));

describe('the sync list comes from tiers.js', () => {
  it('is DEVICE_TABLES, and holds no never-stored table', () => {
    expect(eng.SYNCED_TABLES).toEqual(tiers.DEVICE_TABLES);
    expect(eng.SYNCED_TABLES.filter((t) => tiers.neverStored(t))).toEqual([]);
    // Every table it syncs is in exactly one tier.
    expect(eng.SYNCED_TABLES.every((t) => tiers.tierOf(t) !== null)).toBe(true);
  });

  it('removes the online-only tables whose screens say "needs internet", keeps the one the Day Book still needs', () => {
    expect(NEVER().sort()).toEqual([
      'attendance', 'bom', 'bom_components', 'gl_journals', 'gl_lines', 'movement_log', 'payroll',
      'production_costs', 'production_order_materials', 'production_orders', 'sale_batch_consumption',
    ]);
    expect(tiers.ONLINE_ONLY_STILL_STORED).toEqual(['account_transactions']);
    expect(eng.SYNCED_TABLES).toContain('account_transactions');
    for (const t of ['movement_log', 'payroll']) expect(eng.SYNCED_TABLES).not.toContain(t);
    // 29 before the "needs internet" change: movement_log and payroll left.
    expect(eng.SYNCED_TABLES).toHaveLength(27);
  });

  it('the delta pull skips the ledger, which has no updated_at to ask by', () => {
    expect(tiers.NO_DELTA).toEqual(['account_transactions']);
    expect(eng.DELTA_TABLES).toEqual(eng.SYNCED_TABLES.filter((t) => t !== 'account_transactions'));
    expect(eng.DELTA_TABLES).toHaveLength(26);
  });
});

describe('delta pull: one shop', () => {
  it('filters every delta read by the signed-in shop', async () => {
    await cache.setMeta('bulkSyncCompletedAt', NOW.toISOString());
    outbox.setActiveOwner(A);
    const res = await eng.pullDeltas();
    expect(res.ran).toBe(true);
    const deltas = pg.requests.filter((r) => has(r, 'updated_at', (v) => v.startsWith('gt.')));
    expect(deltas).toHaveLength(eng.DELTA_TABLES.length);
    expect(deltas.every((r) => has(r, 'tenant_id', (v) => v === `eq.${A}`))).toBe(true);
    // The ledger is not asked by updated_at (it has none), and that no longer
    // makes every pull a failed one.
    expect(pg.requests.filter((r) => r.table === 'account_transactions')).toEqual([]);
    expect(res.ok).toBe(true);
    expect(res.failed).toEqual([]);
  });

  it('never stores, nor reads back, a row of another shop the server returns anyway', async () => {
    await cache.setMeta('bulkSyncCompletedAt', NOW.toISOString());
    pg.db.sales = [row('S-A', A), row('S-B', B)];
    pg.db.clients = [row('C-A', A, 2), row('C-B', B, 1)];
    pg.opts.ignoreTenantFilter = true;   // RLS shows both shops
    outbox.setActiveOwner(A);
    await eng.pullDeltas();
    outbox.setActiveOwner(null);         // read unfiltered: what is on disk
    expect((await cache.getRecords('sales')).map((r) => r.id)).toEqual(['S-A']);
    expect((await cache.getRecords('clients')).map((r) => r.id)).toEqual(['C-A']);
  });

  it('pulls nothing when no shop is known (signed out, or an account with no shop)', async () => {
    await cache.setMeta('bulkSyncCompletedAt', NOW.toISOString());
    outbox.setActiveOwner(null);
    expect((await eng.pullDeltas()).ran).toBe(false);
    outbox.setActiveOwner('user:u1');
    expect((await eng.pullDeltas()).ran).toBe(false);
    expect(pg.requests).toHaveLength(0);
  });

  it('stores nothing more once another shop signs in mid-pull, and keeps that watermark', async () => {
    await cache.setMeta('bulkSyncCompletedAt', NOW.toISOString());
    pg.db.sales = [row('S-A', A)];
    outbox.setActiveOwner(A);
    const release = pg.hold((r) => r.table === 'sales');
    const p = eng.pullDeltas();
    await new Promise((r) => setTimeout(r, 20));
    outbox.setActiveOwner(B);
    release();
    const res = await p;
    expect(res.failed).toContain('sales');
    outbox.setActiveOwner(null);
    expect(await cache.getRecords('sales')).toEqual([]);
    expect(await cache.getMeta('lastSync:sales')).toBeUndefined();
  });

  it('a failed read does not move the watermark', async () => {
    await cache.setMeta('bulkSyncCompletedAt', NOW.toISOString());
    await cache.setMeta('lastSync:expenses', ts(100));
    pg.db.expenses = [row('E1', A)];
    const real = globalThis.fetch;
    globalThis.fetch = async (input, init) => {
      if (String(typeof input === 'string' ? input : input.url).includes('/expenses?')) throw new TypeError('Failed to fetch');
      return real(input, init);
    };
    try {
      outbox.setActiveOwner(A);
      const res = await eng.pullDeltas();
      expect(res.failed).toEqual(['expenses']);
      expect(await cache.getMeta('lastSync:expenses')).toBe(ts(100));
    } finally {
      globalThis.fetch = real;
    }
  });

  it('more than a page of changes, 1500 of them stamped alike, all arrive in one cycle', async () => {
    await cache.setMeta('bulkSyncCompletedAt', NOW.toISOString());
    const same = ts(5);
    // ids are digit strings: the fake compares id.gt numerically.
    pg.db.expenses = [
      ...Array.from({ length: 300 }, (_, i) => row(String(100000 + i), A, 10 + i)),
      ...Array.from({ length: 1500 }, (_, i) => ({ ...row(String(200000 + i), A), updated_at: same })),
      row('300000', A, 1),
    ];
    outbox.setActiveOwner(A);
    const res = await eng.pullDeltas();
    expect(res.failed).toEqual([]);
    outbox.setActiveOwner(null);
    expect(await cache.getRecords('expenses')).toHaveLength(1801);
    expect(await cache.getMeta('lastSync:expenses')).toBe(ts(1));
    // Nothing new: the next pull asks once and gets nothing.
    pg.reset();
    outbox.setActiveOwner(A);
    await eng.pullDeltas();
    const again = pg.requests.filter((r) => r.table === 'expenses');
    expect(again).toHaveLength(1);
    expect(again[0].bytes).toBe(2);
  });
});

describe('online-only tables', () => {
  it('are never requested by the delta pull or by bulkSync', async () => {
    for (const t of NEVER()) pg.db[t] = [row(`${t}-1`, A)];
    await cache.setMeta('bulkSyncCompletedAt', NOW.toISOString());
    outbox.setActiveOwner(A);
    await eng.pullDeltas();
    await eng.bulkSync(A);
    expect(pg.requests.filter((r) => NEVER().includes(r.table))).toEqual([]);
  });

  it('are never written to the computer, whoever asks', async () => {
    outbox.setActiveOwner(A);
    for (const t of NEVER()) {
      await cache.putRecords(t, [row(`${t}-1`, A)]);
      await hook.upsertCachedRows(t, [row(`${t}-2`, A)]);
    }
    outbox.setActiveOwner(null);
    for (const t of NEVER()) expect(await cache.getRecords(t)).toEqual([]);
  });

  it('fetchWithCache reads them from the server without storing them, and fails honestly offline', async () => {
    pg.db.production_orders = [row('PO1', A)];
    outbox.setActiveOwner(A);
    const { supabase } = await import('../supabase.js');
    const q = () => supabase.from('production_orders').select('*').eq('tenant_id', A);
    const online = await hook.fetchWithCache('production_orders', q);
    expect(online).toMatchObject({ fromCache: false, error: null });
    expect(online.data.map((r) => r.id)).toEqual(['PO1']);
    expect(await cache.getRecords('production_orders')).toEqual([]);
    const rcr = await hook.readCacheThenRevalidate('production_orders', q, () => {});
    expect(rcr.map((r) => r.id)).toEqual(['PO1']);
    expect(await cache.getRecords('production_orders')).toEqual([]);

    navigator.onLine = false;
    try {
      await expect(hook.fetchWithCache('production_orders', q)).rejects.toThrow(/internet/i);
    } finally {
      navigator.onLine = true;
    }
    // A table still stored keeps the old offline behaviour: the local copy.
    await cache.putRecords('account_transactions', [row('M1', A)]);
    navigator.onLine = false;
    try {
      const off = await hook.fetchWithCache('account_transactions', q);
      expect(off.fromCache).toBe(true);
      expect(off.data.map((r) => r.id)).toEqual(['M1']);
    } finally {
      navigator.onLine = true;
    }
  });
});

describe('a figure that needs the internet (readFromServer)', () => {
  it('reads the server; never stores an online-only table; refreshes the copy of one still stored', async () => {
    pg.db.movement_log = [row('M1', A)];
    pg.db.account_transactions = [row('AT1', A)];
    outbox.setActiveOwner(A);
    const { supabase } = await import('../supabase.js');
    const q = (t) => () => supabase.from(t).select('*').eq('tenant_id', A);
    expect((await hook.readFromServer('movement_log', q('movement_log'))).map((r) => r.id)).toEqual(['M1']);
    expect(await cache.getRecords('movement_log')).toEqual([]);
    expect((await hook.readFromServer('account_transactions', q('account_transactions'))).map((r) => r.id)).toEqual(['AT1']);
    expect((await cache.getRecords('account_transactions')).map((r) => r.id)).toEqual(['AT1']);
  });

  it('offline: throws "offline" without asking, and never hands back the stored copy', async () => {
    await cache.putRecords('account_transactions', [row('AT-OLD', A)]);
    outbox.setActiveOwner(A);
    const { supabase } = await import('../supabase.js');
    pg.reset();
    navigator.onLine = false;
    try {
      const err = await hook.readFromServer('account_transactions', () => supabase.from('account_transactions').select('*')).catch((e) => e);
      expect(err.offline).toBe(true);
      expect(err.message).toMatch(/internet/i);
      expect(pg.requests).toEqual([]);
    } finally {
      navigator.onLine = true;
    }
  });

  it('no answer in 15 seconds: a timeout error whose reason is the drawn one', async () => {
    vi.useFakeTimers();
    try {
      const p = hook.readFromServer('payroll', () => new Promise(() => {})).catch((e) => e);
      await vi.advanceTimersByTimeAsync(15000);
      const err = await p;
      expect(err.timeout).toBe(true);
      expect(err.message).toBe('no answer after 15 seconds');
    } finally {
      vi.useRealTimers();
    }
  });

  it('a refusal is the server\'s own error, untouched', async () => {
    const err = await hook.readFromServer('payroll', async () => ({ data: null, error: { message: 'permission denied for table payroll', code: '42501' } })).catch((e) => e);
    expect(err).toEqual({ message: 'permission denied for table payroll', code: '42501' });
  });
});

describe('bulkSync is filtered by shop, with no unfiltered retry', () => {
  it('an error naming a column is the table failing, not an unfiltered read', async () => {
    pg.db.users = [row('U-A', A), row('U-B', B)];
    const real = globalThis.fetch;
    globalThis.fetch = async (input, init) => {
      const u = String(typeof input === 'string' ? input : input.url);
      if (u.includes('/users?') && u.includes('tenant_id=')) {
        return new Response(JSON.stringify({ message: 'column users.tenant_id does not exist', code: '42703' }), { status: 400, headers: { 'content-type': 'application/json' } });
      }
      return real(input, init);
    };
    try {
      outbox.setActiveOwner(A);
      const res = await eng.bulkSync(A);
      expect(res.errors.map((e) => e.table)).toEqual(['users']);
      expect(pg.requests.filter((r) => r.table === 'users' && !has(r, 'tenant_id', () => true))).toEqual([]);
      expect(await cache.getRecords('users')).toEqual([]);
    } finally {
      globalThis.fetch = real;
    }
  });
});

describe('the one-time tidy of the local copy', () => {
  it('removes other shops and online-only rows from the cache, and leaves the outbox untouched', async () => {
    // What an older version left on disk: written straight to IndexedDB,
    // since putRecords now refuses online-only tables.
    const { getDb } = await import('./db.js');
    const db = await getDb();
    await db.put('records', { _key: 'bom:BOM1', table: 'bom', id: 'BOM1', data: row('BOM1', A) });
    await db.put('records', { _key: 'sale_batch_consumption:SBC1', table: 'sale_batch_consumption', id: 'SBC1', data: row('SBC1', A) });
    await db.put('records', { _key: 'expenses:E-B', table: 'expenses', id: 'E-B', data: row('E-B', B) });
    await db.put('records', { _key: 'expenses:E-A', table: 'expenses', id: 'E-A', data: row('E-A', A) });
    await db.put('products', row('P-B', B));
    await db.put('products', row('P-A', A));
    await cache.setMeta('lastSync:bom', ts(3));
    await cache.setMeta('lastSync:expenses', ts(3));

    // Queued work of both shops, one of them an online-only table.
    outbox.setActiveOwner(B);
    await outbox.enqueue({ table: 'expenses', type: 'insert', payload: { id: 'Q-B', tenant_id: B } });
    outbox.setActiveOwner(A);
    await outbox.enqueue({ table: 'bom', type: 'insert', payload: { id: 'Q-A', tenant_id: A } });
    const before = await outbox.allOps();

    await cache.setMeta('bulkSyncCompletedAt', NOW.toISOString());
    outbox.setActiveOwner(A);
    await eng.pullDeltas();

    expect(await outbox.allOps()).toEqual(before);
    outbox.setActiveOwner(null);   // unfiltered: what is on disk
    expect((await cache.getRecords('expenses')).map((r) => r.id)).toEqual(['E-A']);
    expect((await cache.getRecords('products')).map((r) => r.id)).toEqual(['P-A']);
    expect(await db.get('records', 'bom:BOM1')).toBeUndefined();
    expect(await db.get('records', 'sale_batch_consumption:SBC1')).toBeUndefined();
    expect(await cache.getMeta('lastSync:bom')).toBeUndefined();
    expect(await cache.getMeta('lastSync:expenses')).toBe(ts(3));
    expect(await cache.getMeta('cacheScopedTo')).toBe(A);
  });

  it('runs once per shop', async () => {
    outbox.setActiveOwner(A);
    expect((await cache.pruneCache(A)).ran).toBe(true);
    expect((await cache.pruneCache(A)).ran).toBe(false);
    expect(await cache.getMeta('cacheTidyVersion')).toBe(cache.CACHE_TIDY_VERSION);
  });

  it('runs again on an install that already tidied once, and removes the pay runs and movement log it holds', async () => {
    // What v1.6.28 left: tidied for this shop (no version recorded then), and
    // still holding the three tables it kept back, with their watermarks.
    const { getDb } = await import('./db.js');
    const db = await getDb();
    await db.put('records', { _key: 'movement_log:M1', table: 'movement_log', id: 'M1', data: row('M1', A) });
    await db.put('records', { _key: 'payroll:P1', table: 'payroll', id: 'P1', data: row('P1', A) });
    await db.put('records', { _key: 'account_transactions:AT1', table: 'account_transactions', id: 'AT1', data: row('AT1', A) });
    await db.put('records', { _key: 'expenses:E-A', table: 'expenses', id: 'E-A', data: row('E-A', A) });
    await cache.setMeta('lastSync:movement_log', ts(3));
    await cache.setMeta('lastSync:payroll', ts(3));
    await cache.setMeta('lastSync:expenses', ts(3));
    await cache.setMeta('cacheScopedTo', A);
    expect(await cache.getMeta('cacheTidyVersion')).toBeUndefined();

    // Queued work, including a pay-run row: the outbox is never opened.
    outbox.setActiveOwner(A);
    await outbox.enqueue({ table: 'payroll', type: 'insert', payload: { id: 'Q-P', tenant_id: A } });
    await outbox.enqueue({ table: 'account_transactions', type: 'insert', payload: { id: 'Q-AT', tenant_id: A } });
    const before = await outbox.allOps();

    await cache.setMeta('bulkSyncCompletedAt', NOW.toISOString());
    await eng.pullDeltas();

    expect(await db.get('records', 'movement_log:M1')).toBeUndefined();
    expect(await db.get('records', 'payroll:P1')).toBeUndefined();
    expect(await cache.getMeta('lastSync:movement_log')).toBeUndefined();
    expect(await cache.getMeta('lastSync:payroll')).toBeUndefined();
    // What still belongs on this computer stays: the ledger (the Day Book
    // reads it offline) and everything else.
    expect(await db.get('records', 'account_transactions:AT1')).toBeDefined();
    expect((await cache.getRecords('account_transactions')).map((r) => r.id)).toEqual(['AT1']);
    expect(await db.get('records', 'expenses:E-A')).toBeDefined();
    expect(await cache.getMeta('lastSync:expenses')).toBe(ts(3));
    expect(await outbox.allOps()).toEqual(before);
    expect(await cache.getMeta('cacheTidyVersion')).toBe(2);
    expect(await cache.getMeta('cacheScopedTo')).toBe(A);
    // And once is enough.
    expect((await cache.pruneCache(A)).ran).toBe(false);
  });
});

describe('local reads', () => {
  it('return only the signed-in shop\'s rows', async () => {
    const { getDb } = await import('./db.js');
    const db = await getDb();
    await db.put('products', row('P-A', A));
    await db.put('products', row('P-B', B));
    await db.put('records', { _key: 'expenses:E-B', table: 'expenses', id: 'E-B', data: row('E-B', B) });
    outbox.setActiveOwner(A);
    expect((await cache.getRecords('products')).map((r) => r.id)).toEqual(['P-A']);
    expect(await cache.getRecords('expenses')).toEqual([]);
  });
});
