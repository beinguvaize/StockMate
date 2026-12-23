import 'fake-indexeddb/auto';
import { describe, it, expect, vi, beforeAll, beforeEach, afterEach } from 'vitest';
import { installMiniDom } from '../../test/miniDom.js';
import { fakePostgrest } from '../fakePostgrest.testutil.js';

// The Dashboard opening: waiting bills are sent at once, the table checks wait
// for its figures, and no bill is ever kept back by that wait. Real engine,
// outbox and device database; the server is in memory.
const T = '3d666d92-f5b4-44c3-a811-270557ad2fc6';
let pg; let M; let refuse;
const wait = (ms = 40) => new Promise((r) => setTimeout(r, ms));
const bill = (id) => M.outbox.enqueueAll([{ table: 'process_sale', type: 'rpc', payload: { p_id: id, p_tenant_id: T } }]);
const sent = () => pg.requests.filter((r) => r.table === 'rpc/process_sale').map((r) => r.body?.p_id ?? r.table);
const checks = () => pg.requests.filter((r) => r.url.includes('updated_at=gt')).length;
const at = (path) => { window.location.pathname = path; };

beforeAll(() => {
  installMiniDom();
  localStorage.setItem('sm-auth-token', JSON.stringify({ access_token: 't', refresh_token: 'r', token_type: 'bearer', expires_in: 3600, expires_at: Math.floor(Date.now() / 1000) + 86400 * 3650, user: { id: 'u1', aud: 'authenticated' } }));
  vi.stubEnv('VITE_SUPABASE_URL', 'https://fake.supabase.co'); vi.stubEnv('VITE_SUPABASE_ANON_KEY', 'anon');
});
beforeEach(async () => {
  Object.defineProperty(globalThis, 'navigator', { value: { userAgent: 'Chrome/131', onLine: true, language: 'en' }, configurable: true, writable: true });
  vi.spyOn(console, 'warn').mockImplementation(() => {}); vi.spyOn(console, 'info').mockImplementation(() => {});
  vi.resetModules();
  refuse = false;
  globalThis.fetch = async (i, init) => {
    if (refuse && String(i?.url || i).includes('process_sale')) { await pg.fetch(i, init); return new Response(JSON.stringify({ message: 'no stock' }), { status: 400 }); }
    return pg.fetch(i, init);
  };
  M = { outbox: await import('./outbox.js'), eng: await import('./syncEngine.js'), lane: (await import('../readLane.js')).readLane, cache: await import('./cache.js') };
  pg = fakePostgrest(Object.fromEntries(M.eng.DELTA_TABLES.map((t) => [t, []])), { rpc: { process_sale: () => ({ ok: true }) } });
  await M.outbox.clearOps(); await M.cache.clearAll(); M.outbox.setActiveOwner(T);
  at('/dashboard');
});
afterEach(() => { M.lane.leave(); vi.restoreAllMocks(); });

describe('the Dashboard is opening', () => {
  it('a waiting bill goes at once; the checks start when the figures have answered', async () => {
    await bill('Q1');
    const done = M.eng.syncNow(); await wait();
    expect(sent()).toHaveLength(1);
    expect(checks()).toBe(0);
    M.lane.release();
    expect(await done).toBeTruthy();
    expect(checks()).toBe(M.eng.DELTA_TABLES.length);
    expect(sent()).toHaveLength(1);
    expect(await M.outbox.allOps()).toEqual([]);
  });

  it('a bill saved while the checks wait is sent without waiting for them', async () => {
    const done = M.eng.syncNow(); await wait();
    await bill('Q2'); M.eng.syncNow(); await wait();
    expect(sent()).toHaveLength(1);
    expect(checks()).toBe(0);
    await bill('Q3'); M.eng.syncNow(); await wait();
    expect(sent()).toHaveLength(2);
    M.lane.release(); await done;
    expect(sent()).toHaveLength(2);
    expect(checks()).toBe(M.eng.DELTA_TABLES.length);
  });

  it('a bill saved the moment the figures answer is sent before the checks', async () => {
    const done = M.eng.syncNow(); await wait();
    await bill('Q4'); M.lane.release(); M.eng.syncNow();
    await done;
    const order = pg.requests.map((r) => (r.table === 'rpc/process_sale' ? 'bill' : 'check'));
    expect(order[0]).toBe('bill');
    expect(order.filter((x) => x === 'bill')).toHaveLength(1);
  });

  it('a refused bill is tried once per call, as before', async () => {
    refuse = true; await bill('Q5');
    const done = M.eng.syncNow(); await wait();
    M.eng.syncNow(); await wait();
    M.lane.release(); await done;
    expect(sent()).toHaveLength(2);
    expect((await M.outbox.allOps())[0].attempts).toBe(2);
  });

  it('leaving the Dashboard starts the checks', async () => {
    const done = M.eng.syncNow(); await wait();
    M.lane.leave(); await done;
    expect(checks()).toBe(M.eng.DELTA_TABLES.length);
  });

  it('the lock is free while the checks wait, so another tab can send its bills', async () => {
    let held = 0;
    navigator.locks = { request: async (_n, _o, fn) => { if (held) return fn(null); held += 1; try { return await fn({}); } finally { held -= 1; } } };
    const done = M.eng.syncNow(); await wait();
    const other = vi.fn(async () => 'sent');
    expect(await M.eng.withSyncLock(other)).toBe('sent');
    M.lane.release(); await done;
    expect(checks()).toBe(M.eng.DELTA_TABLES.length);
  });

  it('a bill saved while another tab holds the lock is sent as soon as it is free', async () => {
    let held = 0;
    navigator.locks = { request: async (_n, _o, fn) => { if (held) return fn(null); held += 1; try { return await fn({}); } finally { held -= 1; } } };
    const done = M.eng.syncNow(); await wait();
    const other = M.eng.withSyncLock(() => wait(150));
    await bill('Q6'); M.eng.syncNow();
    await other; await wait(400);
    expect(sent()).toHaveLength(1);
    expect(checks()).toBe(0);
    M.lane.release(); await done;
  });
});

describe('nothing waits', () => {
  it.each([['on another page', () => at('/sales')], ['once the figures are in', () => M.lane.release()]])('%s', async (_n, set) => {
    set(); await bill('Q7');
    await M.eng.syncNow();
    expect(sent()).toHaveLength(1);
    expect(checks()).toBe(M.eng.DELTA_TABLES.length);
  });

  it('longer than the limit when the figures never answer', async () => {
    const { createReadLane } = await import('../readLane.js');
    const lane = createReadLane({ checksHeld: () => true, holdMs: 30 });
    const t = Date.now(); await lane.figures();
    expect(Date.now() - t).toBeLessThan(500);
    expect(createReadLane({ checksHeld: () => false }).figures()).toBeNull();
  });
});
