import 'fake-indexeddb/auto';
import { readdirSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

const S = vi.hoisted(() => ({ held: false, log: [], answer: null }));
vi.mock('./supabase', () => ({
  supabase: {}, restInsert: vi.fn(), restUpdate: vi.fn(),
  restRpc: async (name) => { S.log.push(`${name} lock:${S.held}`); if (S.answer) await S.answer; return { data: { success: true }, error: null }; },
}));

const T = 'shop-1';
const wait = (ms) => new Promise((r) => { setTimeout(r, ms); });
let outbox; let send; let release;

/** Another window takes the lock, until release(). */
const otherWindow = () => navigator.locks.request('stockmate-sync', {}, () => new Promise((r) => { release = r; }));

beforeEach(async () => {
  vi.resetModules();
  Object.assign(S, { held: false, log: [], answer: null });
  vi.stubGlobal('navigator', {
    onLine: true,
    userAgent: 'Electron',
    locks: { request: async (_n, opts, fn) => {
      if (S.held && opts?.ifAvailable) return fn(null);
      S.held = true;
      try { return await fn({}); } finally { S.held = false; }
    } },
  });
  outbox = await import('./offline/outbox.js');
  outbox.setActiveOwner(T);
  ({ sendBeforeSignOut: send } = await import('./sendBeforeSignOut.js'));
  for (const op of await outbox.allOps()) await outbox.removeOp(op.opId);
  await outbox.enqueue({ table: 'process_sale', type: 'rpc', payload: { p_id: 'B1', p_tenant_id: T } });
});
afterEach(() => { release?.(); release = null; vi.unstubAllGlobals(); });

describe('a stopped shop sends what is waiting before the sign-out', () => {
  it('under the lock', async () => {
    await send({ limit: 2000 });
    expect(S.log).toEqual(['process_sale lock:true']);
    expect(await outbox.allOps()).toEqual([]);
    expect(S.held).toBe(false);
  });

  it('a bill on its way: nobody else gets the lock until the server answered', async () => {
    let answer; S.answer = new Promise((r) => { answer = r; });
    const sending = send({ limit: 2000 });
    while (!S.log.length) await wait(5);
    const { withSyncLock } = await import('./offline/syncEngine.js');
    expect(await withSyncLock(async () => 'discarded')).toBe(null);
    answer(); await sending;
    expect(await withSyncLock(async () => 'free')).toBe('free');
  });

  it('another window holds the lock: it waits, then sends', async () => {
    otherWindow();
    const sending = send({ limit: 2000, every: 5 });
    await wait(40);
    expect(S.log).toEqual([]);
    release(); await sending;
    expect(S.log).toHaveLength(1);
  });

  it('the lock never comes free: it gives up in time, the bill stays, and nothing is sent afterwards', async () => {
    otherWindow();
    await expect(send({ limit: 60, every: 5 })).rejects.toThrow('timed out');
    release(); await wait(60);
    expect(S.log).toEqual([]);
    expect(await outbox.allOps()).toHaveLength(1);
  });

  it('no answer from the server: it gives up in time, and the lock stays with the bill on its way', async () => {
    let answer; S.answer = new Promise((r) => { answer = r; });
    await expect(send({ limit: 60 })).rejects.toThrow('timed out');
    expect(S.held).toBe(true);
    answer(); await wait(40);
    expect(S.held).toBe(false);
  });
});

it('nothing in the app sends the queue outside the lock', () => {
  const files = readdirSync('src', { recursive: true }).map(String).filter((f) => /\.jsx?$/.test(f) && !/\.test\./.test(f));
  expect(files.filter((f) => /pushOutbox\s*\(/.test(readFileSync(join('src', f), 'utf8'))).sort())
    .toEqual(['lib/offline/syncEngine.js', 'lib/sendBeforeSignOut.js']);
});
