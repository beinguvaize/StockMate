/**
 * offline/outbox.js
 * Persistent write outbox backed by IndexedDB.
 *
 * Each entry: { opId, table, type, payload, createdAt, attempts }
 *   type: 'insert' | 'update' | 'delete'
 *
 * enqueue / enqueueAll THROW (LocalWriteError) when an op is not stored: a
 * caller must never report a write as queued that is not on disk. The read
 * and housekeeping functions below stay defensive: they log and fall back.
 */

import { getDb } from './db.js';

/**
 * A local write that DEFINITELY did not happen.
 *
 * Thrown by enqueue / enqueueAll whenever an op cannot be shown to be on disk:
 * no database handle, the add threw, the disk is full, or the op could not be
 * read back after the transaction committed. Callers must not report the
 * write as saved or queued when they see this.
 *
 * `code` is checked by writeOutcome.isTransportFailure so this is never
 * mistaken for an UNCONFIRMED network failure: it is the one case where
 * "Not saved" is the truth.
 *
 * reason: 'disabled' | 'no-db' | 'quota' | 'write-failed' | 'not-read-back'
 */
export class LocalWriteError extends Error {
  constructor(reason, cause) {
    super(LOCAL_WRITE_MESSAGES[reason] || LOCAL_WRITE_MESSAGES['write-failed']);
    this.name = 'LocalWriteError';
    this.code = 'LOCAL_WRITE_FAILED';
    this.reason = reason;
    if (cause) this.cause = cause;
  }
}

const LOCAL_WRITE_MESSAGES = {
  disabled: 'Offline saving is switched off on this computer.',
  'no-db': 'This computer\'s local storage could not be opened.',
  quota: 'This computer\'s storage is full.',
  'write-failed': 'This computer could not store it.',
  'not-read-back': 'This computer could not store it (it was not there when checked).',
};

export const isLocalWriteError = (err) => err?.code === 'LOCAL_WRITE_FAILED';

const isQuota = (err) => {
  const name = err?.name || err?.inner?.name || '';
  return name === 'QuotaExceededError' || /quota/i.test(String(err?.message || ''));
};

/**
 * Add several operations to the outbox ALL OR NOTHING.
 *
 * One IndexedDB transaction: if any add fails the transaction aborts and none
 * of the ops are stored. After it commits every op is read back; only then
 * are the opIds returned. A sale is a process_sale op plus its follow-up
 * updates (discount, amount received), and half a sale in the queue is worse
 * than none.
 *
 * @param {Array<{ table: string, type: string, payload: Object }>} ops
 * @returns {Promise<string[]>} opIds, in order
 * @throws {LocalWriteError}
 */
export async function enqueueAll(ops) {
  const list = (ops || []).filter(Boolean);
  if (!list.length) return [];
  let db;
  try {
    db = await getDb();
  } catch (err) {
    console.error('[offline/outbox] enqueue: could not open the database:', err);
    throw new LocalWriteError('no-db', err);
  }
  if (!db) {
    console.error('[offline/outbox] enqueue: no database handle; op NOT stored', list.map((o) => o.table));
    throw new LocalWriteError('no-db');
  }

  const now = new Date().toISOString();
  const rows = list.map(({ table, type, payload }) => ({
    opId: crypto.randomUUID(),
    table,
    type,
    payload,
    createdAt: now,
    attempts: 0,
  }));

  let tx = null;
  try {
    tx = db.transaction('outbox', 'readwrite');
    // Observed below via Promise.all; this only stops an abort from also
    // surfacing as an unhandled rejection.
    tx.done.catch(() => {});
    const adds = [];
    for (const r of rows) {
      const req = tx.store.add(r);
      req.catch(() => {}); // same: observed by Promise.all, or moot after an abort
      adds.push(req);
    }
    // Every request and tx.done in one Promise.all: a failed add rejects its
    // own promise AND aborts the transaction, so nothing is half-written.
    await Promise.all([...adds, tx.done]);
  } catch (err) {
    // An add that throws synchronously (a payload that cannot be cloned)
    // leaves the transaction ACTIVE with the earlier adds in it, and it would
    // commit them. Abort, so it really is all or nothing.
    try { tx?.abort(); } catch (_) { /* already aborted or finished */ }
    console.error('[offline/outbox] enqueue failed; NOTHING stored:', err, list.map((o) => o.table));
    throw new LocalWriteError(isQuota(err) ? 'quota' : 'write-failed', err);
  }

  // Read back. A committed transaction should mean the rows are there; this
  // is the check that "queued" is true, not assumed.
  try {
    const tx = db.transaction('outbox', 'readonly');
    const found = await Promise.all(rows.map((r) => tx.store.get(r.opId)));
    await tx.done;
    if (found.some((f, i) => !f || f.opId !== rows[i].opId)) {
      console.error('[offline/outbox] enqueue: op missing on read-back', rows.map((r) => r.opId));
      throw new LocalWriteError('not-read-back');
    }
  } catch (err) {
    if (isLocalWriteError(err)) throw err;
    console.error('[offline/outbox] enqueue: read-back failed:', err);
    throw new LocalWriteError('not-read-back', err);
  }
  return rows.map((r) => r.opId);
}

/**
 * Add one operation to the outbox.
 * @param {{ table: string, type: 'insert'|'update'|'delete'|'rpc', payload: Object }} op
 * @returns {Promise<string>} opId, only once the op is on disk and read back
 * @throws {LocalWriteError}
 */
export async function enqueue({ table, type, payload }) {
  const [opId] = await enqueueAll([{ table, type, payload }]);
  return opId;
}

/**
 * Return all pending operations, oldest first.
 * @returns {Promise<Array>}
 */
export async function allOps() {
  try {
    const db = await getDb();
    if (!db) return [];
    const all = await db.getAll('outbox');
    return all.sort((a, b) => (a.createdAt < b.createdAt ? -1 : 1));
  } catch (err) {
    console.error('[offline/outbox] allOps error:', err);
    return [];
  }
}

/**
 * Remove an operation from the outbox (after successful apply).
 * @param {string} opId
 */
export async function removeOp(opId) {
  try {
    const db = await getDb();
    if (!db) return;
    await db.delete('outbox', opId);
  } catch (err) {
    console.error('[offline/outbox] removeOp error:', err);
  }
}

/**
 * Increment the `attempts` counter for an operation and, optionally,
 * persist the most recent error message + an explicit status so the
 * Sync Diagnostics screen can show why a job is stuck.
 *
 * @param {string} opId
 * @param {object} [meta] - { lastError, status }
 */
export async function bumpAttempts(opId, meta = {}) {
  try {
    const db = await getDb();
    if (!db) return;
    const op = await db.get('outbox', opId);
    if (!op) return;
    await db.put('outbox', {
      ...op,
      attempts: (op.attempts || 0) + 1,
      lastAttemptAt: new Date().toISOString(),
      lastError: meta.lastError ?? op.lastError ?? null,
      status:    meta.status    ?? op.status    ?? 'PENDING',
    });
  } catch (err) {
    console.error('[offline/outbox] bumpAttempts error:', err);
  }
}

/**
 * Mark every FAILED op back to PENDING with a fresh attempt count of 0,
 * used by the Sync Diagnostics "Retry All" button.
 */
export async function resetFailed() {
  try {
    const db = await getDb();
    if (!db) return 0;
    const all = await db.getAll('outbox');
    let reset = 0;
    const tx = db.transaction('outbox', 'readwrite');
    for (const op of all) {
      if (op.status === 'FAILED') {
        await tx.store.put({
          ...op,
          status: 'PENDING',
          attempts: 0,
          lastError: null,
          lastAttemptAt: null,
        });
        reset += 1;
      }
    }
    await tx.done;
    return reset;
  } catch (err) {
    console.error('[offline/outbox] resetFailed error:', err);
    return 0;
  }
}

/**
 * Wipe every queued op. Called on tenant switch — replaying another
 * tenant's queued writes under a new login would cross-post data.
 */
export async function clearOps() {
  try {
    const db = await getDb();
    if (!db) return;
    const tx = db.transaction('outbox', 'readwrite');
    await tx.objectStore('outbox').clear();
    await tx.done;
  } catch (err) {
    console.error('[offline/outbox] clearOps error:', err);
  }
}

/**
 * Count pending operations.
 * @returns {Promise<number>}
 */
export async function pendingCount() {
  try {
    const db = await getDb();
    if (!db) return 0;
    return await db.count('outbox');
  } catch (err) {
    console.error('[offline/outbox] pendingCount error:', err);
    return 0;
  }
}

/** Ops that carry a bill: a queued sale. Everything else is "another change". */
const BILL_OPS = new Set(['process_sale']);

/**
 * What is waiting in the outbox, in the terms the cashier needs.
 *
 *   { total, failed, bills, failedBills }
 *
 * `failed` are ops the sync engine has given up on (status FAILED after
 * MAX_NON_NETWORK_ATTEMPTS refusals by the server). They stay in the outbox
 * and are retried on every sync, but they will not go through on their own.
 *
 * THROWS if the outbox cannot be read. Unlike allOps(), an unreadable outbox
 * must not look like an empty one here: Clear Local Data asks this question
 * before wiping, and "could not look" is not "nothing to lose".
 */
export async function outboxSummary() {
  const db = await getDb();
  if (!db) throw new LocalWriteError('no-db');
  const all = await db.getAll('outbox');
  const out = { total: all.length, failed: 0, bills: 0, failedBills: 0 };
  for (const op of all) {
    const bill = BILL_OPS.has(op?.table);
    if (bill) out.bills += 1;
    if (op?.status === 'FAILED') {
      out.failed += 1;
      if (bill) out.failedBills += 1;
    }
  }
  return out;
}
