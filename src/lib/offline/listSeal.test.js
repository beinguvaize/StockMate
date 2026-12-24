import 'fake-indexeddb/auto';
import { describe, it, expect, vi, beforeAll, beforeEach, afterEach } from 'vitest';
import { createClient } from '@supabase/supabase-js';
import { installMiniDom } from '../../test/miniDom.js';
import { fakePostgrest } from '../fakePostgrest.testutil.js';
import { fetchAllPages } from '../fetchAllPages.js';

// A list is read whole once; the next screen that opens asks what changed.
// Real adapter, device database, outbox and supabase-js; the server is in memory.
// Pages can be made short, so a long list need not be.
vi.mock('../fetchAllPages.js', async (orig) => ({ ...(await orig()), get PAGE_SIZE() { return pageSize; } }));
const T = '3d666d92-f5b4-44c3-a811-270557ad2fc6';
const NOW = Date.parse('2026-12-10T06:00:00Z');
const iso = (min) => new Date(NOW + min * 60000).toISOString();
const row = (id, name, x = {}) => ({ id, tenant_id: T, name, stock: 5, updated_at: iso(-1000), deleted_at: null, ...x });
const byName = (a, b) => a.name.localeCompare(b.name);

let clock; let pg; let H; let cache; let outbox; let readStore; let restoredAt; let probeFails; let tombs; let tooMany; let pageSize;

const probe = ({ p_tenant_id, p_since }, db) => {
  if (probeFails) throw new Error('probe down');
  const t = {};
  for (const [k, { t: tbl, s }] of Object.entries(p_since)) {
    const c = db[tbl].filter((r) => r.tenant_id === p_tenant_id && Date.parse(r.updated_at) > Date.parse(s)).length;
    t[k] = { c: tooMany != null && NOW + tooMany * 60000 > Date.parse(s) ? 1000 : c, m: null, ...(tombs[tbl] ? { d: tombs[tbl].filter(([, at]) => Date.parse(at) > Date.parse(s)), dx: false } : {}) };
  }
  return { v: 2, now: iso(clock), restored_at: restoredAt, t };
};
const client = () => createClient('https://fake.supabase.co', 'anon', { global: { fetch: (...a) => pg.fetch(...a) }, auth: { persistSession: false, autoRefreshToken: false } });

beforeAll(installMiniDom);
beforeEach(async () => {
  vi.resetModules();
  clock = 0; restoredAt = null; probeFails = false; tombs = {}; tooMany = null; pageSize = 1000;
  vi.useFakeTimers({ toFake: ['Date'], now: NOW });
  Object.defineProperty(globalThis, 'navigator', { value: { userAgent: 'Chrome/131', onLine: true }, configurable: true, writable: true });
  vi.spyOn(console, 'warn').mockImplementation(() => {});
  const mode = await import('./mode.js');
  outbox = await import('./outbox.js');
  cache = await import('./cache.js');
  H = await import('./hookAdapter.js');
  ({ readStore } = await import('../readStore.js'));
  await cache.clearAll();
  await outbox.clearOps();
  outbox.setActiveOwner(T); mode.ensureLocalFirstFor(T);
  readStore.setScope({ userId: 'u1', tenantId: T });
  pg = fakePostgrest({
    products: [row('p3', 'Atta'), row('p1', 'Rice'), row('p2', 'Sugar')],
    clients: [row('c1', 'Asha')],
    users: [row('u1', 'Owner'), row('u2', 'Staff')],
  }, { rpc: { phone_sync_probe: probe } });
});
afterEach(() => { vi.useRealTimers(); vi.restoreAllMocks(); });

/** One screen opening one list; resolves with what the server side gave. */
const open = (table = 'products', { reuse = true } = {}) => new Promise((resolve, reject) => {
  const c = client();
  const t = setTimeout(() => reject(new Error(`${table}: no answer`)), 2000);
  H.readCacheThenRevalidate(table,
    () => fetchAllPages(() => c.from(table).select('*').is('deleted_at', null).eq('tenant_id', T).order('name'), { label: table, pageSize }),
    (rows) => { clearTimeout(t); setTimeout(() => resolve(rows), 80); },   // time for the seal
    { key: table, tenantId: T, reuse, owner: {}, delta: { client: c, compare: byName } });
});
const asked = () => { const r = pg.requests.map((q) => (q.table.startsWith('rpc/') ? 'probe' : `${q.table}${q.url.includes('updated_at=gt') ? ' changes' : ' whole'}`)); pg.requests.length = 0; return r.sort(); };
const later = (min) => { clock += min; vi.setSystemTime(NOW + clock * 60000); };
const server = (table, id) => pg.db[table].find((r) => r.id === id);
const names = (rows) => rows.map((r) => r.name);

describe('a list that has not changed is not read again', () => {
  it('the second open asks one question and gives the same rows, in the server order', async () => {
    const first = await open();
    expect(asked()).toEqual(['probe', 'products whole']);
    later(30);
    const second = await open();
    expect(asked()).toEqual(['probe']);
    expect(second).toEqual(first);
  });

  it('several lists opening together share the question', async () => {
    await Promise.all([open(), open('clients')]); asked();
    later(30);
    await Promise.all([open(), open('clients')]);
    expect(asked()).toEqual(['probe']);
  });

  it('a row changed elsewhere is the only one read', async () => {
    await open(); asked(); later(30);
    Object.assign(server('products', 'p1'), { stock: 2, updated_at: iso(clock) });
    const rows = await open();
    expect(asked()).toEqual(['probe', 'products changes']);
    expect(rows.find((r) => r.id === 'p1').stock).toBe(2);
    expect(names(rows)).toEqual(['Atta', 'Rice', 'Sugar']);
    expect((await cache.getRecords('products')).find((r) => r.id === 'p1').stock).toBe(2);
  });

  it('rows added and deleted elsewhere arrive', async () => {
    await open(); later(30);
    Object.assign(server('products', 'p2'), { deleted_at: iso(clock), updated_at: iso(clock) });
    pg.db.products.push(row('p9', 'Dal', { updated_at: iso(clock) }));
    later(10);
    expect(names(await open())).toEqual(['Atta', 'Dal', 'Rice']);
    asked(); later(30);
    expect(names(await open())).toEqual(['Atta', 'Dal', 'Rice']);
    expect(asked()).toEqual(['probe']);
  });

  it('a row deleted for good elsewhere goes', async () => {
    await open('users'); later(30);
    pg.db.users = pg.db.users.filter((r) => r.id !== 'u2');
    tombs.users = [['u2', iso(clock)]];
    expect(names(await open('users'))).toEqual(['Owner']);
  });
});

describe('anything unsure reads the whole list, as before', () => {
  const again = async () => { asked(); const rows = await open(); return [rows, asked()]; };

  it('after this device changed its own copy', async () => {
    await open(); later(30);
    await H.decrementCachedStock([{ id: 'p1', quantity: 3 }]);
    const [rows, reqs] = await again();
    expect(reqs).toContain('products whole');
    expect(rows.find((r) => r.id === 'p1').stock).toBe(5);
  });

  it('after a local edit or a queued write', async () => {
    await open(); later(30);
    await H.upsertCachedRow('products', row('p1', 'Rice', { stock: 99 }));
    expect((await again())[1]).toContain('products whole');
    await H.localFirstWrite({ table: 'products', type: 'update', payload: { id: 'p1', tenant_id: T, stock: 1 }, cacheRow: { id: 'p1', tenant_id: T, stock: 1 } });
    expect((await again())[1]).toContain('products whole');
  });

  it('on another day, for another user, and after a restore', async () => {
    await open(); later(24 * 60);
    expect((await again())[1]).toContain('products whole');
    readStore.setScope({ userId: 'u2', tenantId: T });
    expect((await again())[1]).toContain('products whole');
    later(10); restoredAt = iso(clock);
    expect((await again())[1]).toContain('products whole');
  });

  it('when a row is missing from the copy, or the question fails', async () => {
    await open(); later(30);
    await cache.removeRecord('products', 'p1');
    const [rows, reqs] = await again();
    expect(reqs).toContain('products whole');
    expect(names(rows)).toEqual(['Atta', 'Rice', 'Sugar']);
    probeFails = true;
    const [rows2, reqs2] = await again();
    expect(reqs2).toContain('products whole');
    expect(names(rows2)).toEqual(['Atta', 'Rice', 'Sugar']);
  });

  it('Refresh, a save and a realtime event', async () => {
    await open(); asked(); later(30);
    await open('products', { reuse: false });
    expect(asked()).toEqual(['products whole']);
  });
});

describe('a whole read that had to be made seals the list again', () => {
  const wholeThenAsk = async () => {
    asked(); const rows = await open();
    expect(asked()).toEqual(['probe', 'products whole']);
    later(30);
    expect(await open()).toEqual(rows);
    expect(asked()).toEqual(['probe']);
  };

  it('after a restore', async () => {
    await open(); later(30); restoredAt = iso(clock); later(10);
    await wholeThenAsk();
  });

  it('after too many changes to read one by one', async () => {
    await open(); later(30);
    tooMany = clock;                        // as if 1,000 rows moved now
    later(10);
    await wholeThenAsk();
  });

  it('after a row went missing from the copy', async () => {
    await open(); later(30);
    await cache.removeRecord('products', 'p1');
    await wholeThenAsk();
  });

  it('a change made while the whole list was being read is seen by the next open', async () => {
    await open(); later(30); restoredAt = iso(clock); later(10);
    const real = pg.fetch; let hit = false;
    pg.fetch = async (...a) => {
      const res = await real(...a);
      if (!hit && String(a[0]?.url ?? a[0]).includes('/products')) { hit = true; Object.assign(server('products', 'p1'), { stock: 1, updated_at: iso(clock) }); }
      return res;
    };
    expect((await open()).find((r) => r.id === 'p1').stock).toBe(5);
    asked(); later(30);
    expect((await open()).find((r) => r.id === 'p1').stock).toBe(1);
    expect(asked()).toEqual(['probe', 'products changes']);
  });

  it('not when this device changed its copy meanwhile, and not when the question failed', async () => {
    await open(); later(30); restoredAt = iso(clock); later(10);
    const real = pg.fetch; let hit = false;
    pg.fetch = async (...a) => {
      if (!hit && String(a[0]?.url ?? a[0]).includes('/products')) { hit = true; await H.decrementCachedStock([{ id: 'p1', quantity: 1 }]); }
      return real(...a);
    };
    await open(); asked(); later(30);
    await open();
    expect(asked()).toEqual(['probe', 'products whole']);
    later(30); probeFails = true;
    await open(); expect(asked()).toEqual(['probe', 'products whole']);
    probeFails = false;
    await open(); expect(asked()).toEqual(['probe']);          // the good seal is still there
  });
});

describe('a list read in pages while rows were being changed', () => {
  // Pages are cut by position. A row that leaves an earlier page during the
  // read pulls the rest up by one, and an untouched row falls between pages.
  beforeEach(() => { pageSize = 10; });
  const many = () => { pg.db.products = Array.from({ length: 15 }, (_, i) => row(`k${i}`, `Item ${String(i).padStart(4, '0')}`)); };
  const deleteDuringRead = () => {
    const real = pg.fetch; let hit = false;
    pg.fetch = async (...a) => {
      const res = await real(...a);
      if (!hit && String(a[0]?.url ?? a[0]).includes('/products')) { hit = true; Object.assign(server('products', 'k5'), { deleted_at: iso(clock), updated_at: iso(clock) }); }
      return res;
    };
  };
  const complete = async () => { later(30); const rows = await open(); expect(rows.length).toBe(14); expect(rows.some((r) => r.id === 'k10')).toBe(true); };

  it('is not sealed: the next open has the row that was missed', async () => {
    many(); deleteDuringRead();
    expect((await open()).some((r) => r.id === 'k10')).toBe(false);   // what the pages gave
    await complete();
  });

  it('nor after a fallback whole read', async () => {
    many(); await open(); later(30); restoredAt = iso(clock); later(10);
    deleteDuringRead(); await open();
    await complete();
  });

  it('is sealed when nothing changed during the read', async () => {
    many(); await open(); asked(); later(30);
    expect(await open()).toHaveLength(15);
    expect(asked()).toEqual(['probe']);
  });
});

describe("the server's order is kept", () => {
  // The server sorts names its own way (here: punctuation ignored), which a
  // browser's sort does not repeat.
  const strip = (r) => r.name.replace(/[^a-z0-9]/gi, '').toLowerCase();
  const order = () => { pg.db.products.sort((a, b) => (strip(a) < strip(b) ? -1 : 1)); };
  const openOrdered = async () => {
    const c = client();
    return new Promise((resolve) => {
      H.readCacheThenRevalidate('products',
        () => fetchAllPages(() => c.from('products').select('*').is('deleted_at', null).eq('tenant_id', T), { label: 'products' }),
        (rows) => setTimeout(() => resolve(rows), 80),
        { key: 'products', tenantId: T, reuse: true, owner: {}, delta: { client: c, compare: byName } });
    });
  };
  beforeEach(() => {
    pg.db.products = ['Atta', '(Basmati) rice', 'Dal', '"Everest" masala', 'Ghee', '-Jaggery', 'Oil', 'oil', 'Salt', 'Tea'].map((n, i) => row(`q${i}`, n));
    order();
  });

  it('a changed row stays where the server had it, and so does every other', async () => {
    const first = names(await openOrdered()); later(30);
    Object.assign(server('products', 'q3'), { stock: 1, updated_at: iso(clock) });
    Object.assign(server('products', 'q7'), { stock: 1, updated_at: iso(clock) });
    const rows = await openOrdered();
    expect(names(rows)).toEqual(first);
    expect(rows.filter((r) => r.stock === 1).map((r) => r.id).sort()).toEqual(['q3', 'q7']);
    later(30);
    expect(names(await openOrdered())).toEqual(first);
  });

  it('a new or renamed row goes to its place; nothing else moves', async () => {
    await openOrdered(); later(30);
    Object.assign(server('products', 'q0'), { name: 'Rava', updated_at: iso(clock) });
    pg.db.products.push(row('q99', 'Flour', { updated_at: iso(clock) }));
    asked();
    const rows = names(await openOrdered());
    expect(asked()).toEqual(['probe', 'products changes']);
    order();
    expect(rows).toEqual(names(pg.db.products));
  });

  it('many new rows: the whole list, in the server order', async () => {
    await openOrdered(); later(30);
    pg.db.products.push(...Array.from({ length: 60 }, (_, i) => row(`m${i}`, `Item ${i}`, { updated_at: iso(clock) })));
    order(); asked();
    expect(names(await openOrdered())).toEqual(names(pg.db.products));
    expect(asked()).toContain('products whole');
  });
});

it('a row still waiting to be sent stays on screen', async () => {
  await open('clients'); later(30);
  await H.localFirstWrite({ table: 'clients', type: 'insert', payload: row('c9', 'New'), cacheRow: row('c9', 'New') });
  expect(names(await open('clients'))).toContain('New');
  later(1);
  expect(names(await open('clients'))).toContain('New');
});
