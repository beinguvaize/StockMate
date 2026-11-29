import { describe, it, expect, beforeEach, afterEach, vi } from 'vitest';
import 'fake-indexeddb/auto';

/**
 * queueMutation / queueFirst: what a hook may claim after trying to queue.
 * ==========================================================================
 *
 * With localStorage sm.localFirst=off, queueMutation used to return null
 * without storing anything and the sale path still answered `queued: true`.
 * Now it throws, and queueFirst turns that into one of three answers:
 * queued (on disk), stop (offline: "Not saved"), or fall through to the
 * server (online).
 */

const DB_NAME = 'stockmate-offline';
let handles = [];

const wipe = () => new Promise((resolve) => {
  const req = indexedDB.deleteDatabase(DB_NAME);
  req.onsuccess = req.onerror = req.onblocked = () => resolve();
});

const stubEnv = ({ override = null, onLine = true } = {}) => {
  vi.stubGlobal('localStorage', { getItem: (k) => (k === 'sm.localFirst' ? override : null), setItem() {}, removeItem() {} });
  vi.stubGlobal('navigator', { onLine, userAgent: 'vitest' });
};

const load = async ({ db = 'real' } = {}) => {
  vi.resetModules();
  vi.doMock('./syncEngine.js', () => ({ syncNow: async () => null }));
  if (db === null) vi.doMock('./db.js', () => ({ getDb: async () => null }));
  else {
    vi.doUnmock('./db.js');
    const dbMod = await import('./db.js');
    dbMod.resetDbHandle();
    const h = await dbMod.getDb();
    if (h) handles.push(h);
  }
  const mode = await import('./mode.js');
  mode.resetLocalFirst();
  mode.configureLocalFirst('T1');
  return { ...(await import('./hookAdapter.js')), ...(await import('./outbox.js')), mode };
};

beforeEach(async () => { vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] }); await wipe(); });
afterEach(async () => {
  for (const h of handles) { try { h.close(); } catch (_) { /* closed */ } }
  handles = [];
  vi.useRealTimers();
  vi.unstubAllGlobals();
  vi.doUnmock('./db.js');
  vi.doUnmock('./syncEngine.js');
  vi.restoreAllMocks();
  await wipe();
});

describe('sm.localFirst=off', () => {
  it('queueMutation refuses instead of pretending: LocalWriteError(disabled)', async () => {
    vi.spyOn(console, 'error').mockImplementation(() => {});
    stubEnv({ override: 'off' });
    const { queueMutation, mode, allOps } = await load();
    expect(mode.localFirstEnabled()).toBe(false);
    const err = await queueMutation({ table: 'process_sale', type: 'rpc', payload: { p_id: 'S' } }).catch((e) => e);
    expect(err).toMatchObject({ code: 'LOCAL_WRITE_FAILED', reason: 'disabled' });
    expect(await allOps()).toEqual([]);
  });

  it('queueFirst online: nothing queued, no stop -> the caller sends to the server', async () => {
    vi.spyOn(console, 'error').mockImplementation(() => {});
    stubEnv({ override: 'off', onLine: true });
    const { queueFirst } = await load();
    const q = await queueFirst({ table: 'process_sale', type: 'rpc', payload: {} }, 'test');
    expect(q.queued).toBe(false);
    expect(q.stop).toBeNull();
  });

  it('queueFirst offline: a ready "Not saved" result, never queued', async () => {
    vi.spyOn(console, 'error').mockImplementation(() => {});
    stubEnv({ override: 'off', onLine: false });
    const { queueFirst } = await load();
    const q = await queueFirst({ table: 'process_sale', type: 'rpc', payload: {} }, 'test');
    expect(q.queued).toBe(false);
    expect(q.stop.success).toBe(false);
    expect(q.stop.error.code).toBe('LOCAL_WRITE_FAILED');
    expect(q.stop.error.message).toBe(
      'Not saved. Offline saving is switched off on this computer. There is no internet connection, so it could not be sent either.');
  });

  it('queueAfterTransportFailure says false, so the caller hands back the transport error', async () => {
    vi.spyOn(console, 'error').mockImplementation(() => {});
    stubEnv({ override: 'off' });
    const { queueAfterTransportFailure } = await load();
    expect(await queueAfterTransportFailure({ table: 'clients', type: 'insert', payload: {} }, 'test')).toBe(false);
  });
});

describe('local-first on', () => {
  it('queueFirst: queued only with the ops on disk, all of them', async () => {
    stubEnv({ override: 'on' });
    const { queueFirst, allOps } = await load();
    const q = await queueFirst([
      { table: 'process_sale', type: 'rpc', payload: { p_id: 'S' } },
      { table: 'sales', type: 'update', payload: { id: 'S', amount_received: 50 } },
    ], 'test');
    expect(q.queued).toBe(true);
    expect(q.opIds).toHaveLength(2);
    expect((await allOps()).map((o) => o.opId).sort()).toEqual([...q.opIds].sort());
  });

  it('no database while offline: stop with "Not saved"', async () => {
    vi.spyOn(console, 'error').mockImplementation(() => {});
    stubEnv({ override: 'on', onLine: false });
    const { queueFirst } = await load({ db: null });
    const q = await queueFirst({ table: 'expenses', type: 'insert', payload: {} }, 'test');
    expect(q.stop.error.message).toMatch(/^Not saved\. This computer's local storage could not be opened\./);
  });

  it('localFirstWrite: local write failed online -> the online write runs and its result is returned', async () => {
    vi.spyOn(console, 'error').mockImplementation(() => {});
    stubEnv({ override: 'on', onLine: true });
    const { localFirstWrite } = await load({ db: null });
    const onlineWrite = vi.fn(async () => ({ success: true, error: null }));
    expect(await localFirstWrite({ table: 'expenses', payload: {}, onlineWrite })).toEqual({ success: true, error: null });
    expect(onlineWrite).toHaveBeenCalledTimes(1);
  });
});
