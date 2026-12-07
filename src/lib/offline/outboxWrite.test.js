import { describe, it, expect, beforeEach, afterEach, vi } from 'vitest';
import 'fake-indexeddb/auto';

/**
 * The outbox write: "queued" only after the op is on disk and read back.
 * ==========================================================================
 *
 * enqueue used to catch every IndexedDB error, log it, and return an opId
 * anyway -- also when there was no database at all -- so a sale could be lost
 * while the till said "Sale recorded". These pin the new contract: it throws
 * a LocalWriteError, and a multi-op write is all or nothing.
 */

const DB_NAME = 'stockmate-offline';
let open = [];

const wipe = () => new Promise((resolve) => {
  const req = indexedDB.deleteDatabase(DB_NAME);
  req.onsuccess = req.onerror = req.onblocked = () => resolve();
});

/** Real outbox over fake-indexeddb. */
const realOutbox = async () => {
  vi.resetModules();
  vi.doUnmock('./db.js');
  const dbMod = await import('./db.js');
  dbMod.resetDbHandle();
  const handle = await dbMod.getDb();
  if (handle) open.push(handle);
  return import('./outbox.js');
};

/** Outbox over a stand-in getDb, for the failures a real IndexedDB will not stage on cue. */
const outboxWithDb = async (db) => {
  vi.resetModules();
  vi.doMock('./db.js', () => ({ getDb: async () => db }));
  return import('./outbox.js');
};

/** A db whose add rejects with `err` and whose transaction aborts. */
const failingDb = (err) => ({
  transaction: () => {
    const done = Promise.reject(err);
    done.catch(() => {});
    return { store: { add: () => Promise.reject(err) }, done, abort: () => {} };
  },
});

beforeEach(async () => { await wipe(); });
afterEach(async () => {
  for (const h of open) { try { h.close(); } catch (_) { /* closed */ } }
  open = [];
  vi.doUnmock('./db.js');
  vi.restoreAllMocks();
  await wipe();
});

describe('enqueue fails loudly', () => {
  it('no database handle: throws LocalWriteError(no-db), never returns an opId', async () => {
    vi.spyOn(console, 'error').mockImplementation(() => {});
    const { enqueue, isLocalWriteError } = await outboxWithDb(null);
    const err = await enqueue({ table: 'process_sale', type: 'rpc', payload: { p_id: 'S1' } }).catch((e) => e);
    expect(isLocalWriteError(err)).toBe(true);
    expect(err.reason).toBe('no-db');
    expect(err.code).toBe('LOCAL_WRITE_FAILED');
  });

  it('the add throws: LocalWriteError(write-failed), with the cause kept', async () => {
    vi.spyOn(console, 'error').mockImplementation(() => {});
    const cause = Object.assign(new Error('The transaction was aborted'), { name: 'AbortError' });
    const { enqueue } = await outboxWithDb(failingDb(cause));
    const err = await enqueue({ table: 'process_sale', type: 'rpc', payload: {} }).catch((e) => e);
    expect(err.name).toBe('LocalWriteError');
    expect(err.reason).toBe('write-failed');
    expect(err.cause).toBe(cause);
  });

  it('disk full: LocalWriteError(quota) with plain words', async () => {
    vi.spyOn(console, 'error').mockImplementation(() => {});
    const quota = Object.assign(new Error('The quota has been exceeded.'), { name: 'QuotaExceededError' });
    const { enqueue } = await outboxWithDb(failingDb(quota));
    const err = await enqueue({ table: 'process_sale', type: 'rpc', payload: {} }).catch((e) => e);
    expect(err.reason).toBe('quota');
    expect(err.message).toBe("This computer's storage is full.");
  });

  it('getDb itself throws: LocalWriteError(no-db)', async () => {
    vi.spyOn(console, 'error').mockImplementation(() => {});
    vi.resetModules();
    vi.doMock('./db.js', () => ({ getDb: async () => { throw new Error('blocked'); } }));
    const { enqueue } = await import('./outbox.js');
    const err = await enqueue({ table: 't', type: 'insert', payload: {} }).catch((e) => e);
    expect(err.reason).toBe('no-db');
  });

  it('a LocalWriteError is never read as an unconfirmed network failure, even offline', async () => {
    const { LocalWriteError } = await outboxWithDb(null);
    const { isTransportFailure, classifyWriteFailure } = await import('../writeOutcome.js');
    vi.stubGlobal('navigator', { onLine: false });
    try {
      const e = new LocalWriteError('write-failed');
      expect(isTransportFailure(e)).toBe(false);
      expect(classifyWriteFailure(e)).toMatchObject({ kind: 'REJECTED', maySaved: false, title: 'Not saved' });
    } finally {
      vi.unstubAllGlobals();
    }
  });
});

describe('enqueue on a working database', () => {
  it('returns the opId only once the op can be read back', async () => {
    const { enqueue, allOps } = await realOutbox();
    const opId = await enqueue({ table: 'process_sale', type: 'rpc', payload: { p_id: 'SAL-1' } });
    expect(typeof opId).toBe('string');
    const ops = await allOps();
    expect(ops.map((o) => o.opId)).toEqual([opId]);
    expect(ops[0]).toMatchObject({ table: 'process_sale', type: 'rpc', payload: { p_id: 'SAL-1' }, attempts: 0 });
  });

  it('a sale and its follow-up ops go in together, in order', async () => {
    const { enqueueAll, allOps } = await realOutbox();
    const ids = await enqueueAll([
      { table: 'process_sale', type: 'rpc', payload: { p_id: 'SAL-1' } },
      { table: 'sales', type: 'update', payload: { id: 'SAL-1', discount: 10 } },
      { table: 'sales', type: 'update', payload: { id: 'SAL-1', amount_received: 500 } },
    ]);
    expect(ids).toHaveLength(3);
    const ops = await allOps();
    expect(ops.map((o) => o.opId).sort()).toEqual([...ids].sort());
  });

  it('ALL OR NOTHING: one op that cannot be stored leaves none of the sale behind', async () => {
    vi.spyOn(console, 'error').mockImplementation(() => {});
    const { enqueueAll, allOps, isLocalWriteError } = await realOutbox();
    const err = await enqueueAll([
      { table: 'process_sale', type: 'rpc', payload: { p_id: 'SAL-2' } },
      // A function cannot be structured-cloned: IndexedDB refuses this add.
      { table: 'sales', type: 'update', payload: { id: 'SAL-2', bad: () => 1 } },
      { table: 'sales', type: 'update', payload: { id: 'SAL-2', amount_received: 100 } },
    ]).catch((e) => e);
    expect(isLocalWriteError(err)).toBe(true);
    expect(await allOps()).toEqual([]);
  });

  it('outboxSummary counts bills and refused ops; an unreadable outbox throws instead of reading as empty', async () => {
    const { enqueueAll, outboxSummary, bumpAttempts } = await realOutbox();
    const [sale1, , sale2] = await enqueueAll([
      { table: 'process_sale', type: 'rpc', payload: { p_id: 'A' } },
      { table: 'expenses', type: 'insert', payload: { id: 'E' } },
      { table: 'process_sale', type: 'rpc', payload: { p_id: 'B' } },
    ]);
    await bumpAttempts(sale2, { status: 'FAILED', lastError: 'refused' });
    expect(sale1).toBeTruthy();
    // No shop signed in here, so none of them is "mine" (see shopSwitch.test.js).
    expect(await outboxSummary()).toMatchObject({ total: 3, failed: 1, bills: 2, failedBills: 1, mine: 0, otherShop: 3 });

    const broken = await outboxWithDb(null);
    await expect(broken.outboxSummary()).rejects.toMatchObject({ code: 'LOCAL_WRITE_FAILED' });
  });
});
