/**
 * offline/outbox.js
 * Persistent write outbox backed by IndexedDB.
 *
 * Each entry: { opId, table, type, payload, createdAt, seq, attempts, tenantId }
 *   type: 'insert' | 'update' | 'delete'
 *   tenantId: the shop (owner key, see ownerKeyFor) that was signed in when the
 *             op was written. The sync engine only sends an op under that same
 *             shop's session. Entries written before this field existed are
 *             resolved by opOwner() / adoptUntaggedOps().
 *
 * enqueue / enqueueAll THROW (LocalWriteError) when an op is not stored: a
 * caller must never report a write as queued that is not on disk. The read
 * and housekeeping functions below stay defensive: they log and fall back.
 */

import { getDb } from './db.js';

// ─── Which shop owns an op ───────────────────────────────────────────────────
//
// One computer, one outbox, several shops: a cashier signs out and another
// shop signs in. Every op is tagged with the shop that was signed in when it
// was written, and is only ever sent under that shop's session. On a shop
// switch the previous shop's ops are KEPT (never deleted, never sent under the
// new login) and go out when that shop signs in again.

/**
 * The key an op is tagged with: the tenant, or for an account with no tenant
 * (a global admin) the user, so its ops are still never sent by somebody else.
 */
export const ownerKeyFor = (profile) =>
  profile?.tenant_id || (profile?.id ? `user:${profile.id}` : null);

let _activeOwner = null;

/** Set by AuthContext when a shop signs in (null on sign-out). */
export function setActiveOwner(key) { _activeOwner = key || null; }
export function getActiveOwner() { return _activeOwner; }

/**
 * The shop (tenant id) signed in now, or null when none is: signed out, or an
 * account with no shop, whose owner key is "user:<id>" (see ownerKeyFor). The
 * local copy holds this shop's rows only.
 */
export function activeShopId() {
  const o = _activeOwner;
  return o && !String(o).startsWith('user:') ? o : null;
}

/** The tenant id an op's payload names, if any (legacy entries had no tag). */
const payloadTenant = (op) => op?.payload?.tenant_id || op?.payload?.p_tenant_id || null;

/**
 * The shop an op belongs to: its tag, else (an entry written before tagging)
 * the tenant its payload names, else null = unknown. An unknown op is kept but
 * never sent automatically, because nothing proves which shop wrote it.
 */
export const opOwner = (op) => op?.tenantId || payloadTenant(op) || null;

/** True when `op` may be sent under the session of `owner`. */
export const opBelongsTo = (op, owner) => !!owner && opOwner(op) === owner;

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
 * reason: 'disabled' | 'no-db' | 'quota' | 'write-failed' | 'not-read-back' | 'clock-back'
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
  'clock-back': 'This computer\'s date and time are earlier than the last time it was used. Fix the date and time, then save the bill again.',
};

export const isLocalWriteError = (err) => err?.code === 'LOCAL_WRITE_FAILED';

const isQuota = (err) => {
  const name = err?.name || err?.inner?.name || '';
  return name === 'QuotaExceededError' || /quota/i.test(String(err?.message || ''));
};

/**
 * The order entries are sent in: the order they were queued.
 *
 * `seq` is a running number, so it needs no clock: one more than the highest
 * waiting. Two tabs queueing at the same instant may share numbers; entries
 * written together never do, and nor does one queued after another. The
 * time alone was not enough: a bill and the "amount received" after it are
 * written together and share one `createdAt`, so half the time the update was
 * sent first, matched no bill, and was lost. Entries from before `seq` go
 * first, by time, and at the same time a new row goes before a change to it.
 */
let lastSeq = 0;
async function nextSeq(db) {
  try {
    lastSeq = (await db.getAll('outbox')).reduce((m, r) => Math.max(m, r?.seq ?? 0), lastSeq);
  } catch (err) {
    console.warn('[offline/outbox] could not read the last number; using this tab\'s own:', err?.message || err);
  }
  return lastSeq + 1;
}
const RANK = { rpc: 0, insert: 0, update: 1, delete: 2 };
const byQueueOrder = (a, b) => (a.seq ?? 0) - (b.seq ?? 0)
  || (a.createdAt < b.createdAt ? -1 : a.createdAt > b.createdAt ? 1 : 0)
  || (RANK[a.type] ?? 0) - (RANK[b.type] ?? 0);

/**
 * Tell every open tab, this one included, that a row was queued, tried or removed, so
 * the waiting count in the header (OfflineContext, same channel name) moves at
 * once. It carries nothing and nobody waits for it: a browser without it still
 * has the 10 s count, and it can never make a write fail.
 */
function tellChanged() {
  try {
    const ch = new BroadcastChannel('stockmate-outbox');
    ch.postMessage(1);
    ch.close();
  } catch (err) {
    console.warn('[offline/outbox] could not announce the change:', err?.message || err);
  }
}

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
  const owner = _activeOwner;
  const first = await nextSeq(db);
  const rows = list.map(({ table, type, payload }, i) => ({
    opId: crypto.randomUUID(),
    table,
    type,
    payload,
    createdAt: now,
    seq: first + i,
    attempts: 0,
    // Untagged only if nobody is signed in; such an op falls back to opOwner().
    ...(owner ? { tenantId: owner } : {}),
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
  lastSeq = Math.max(lastSeq, rows.at(-1).seq);
  tellChanged();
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
    return all.sort(byQueueOrder);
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
    tellChanged();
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
 * @param {object} [meta] - { lastError, lastCode, status }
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
      lastCode:  meta.lastCode  ?? op.lastCode  ?? null,
      status:    meta.status    ?? op.status    ?? 'PENDING',
    });
    tellChanged();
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
          lastCode: null,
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
 * Wipe every queued op, every shop's. Only Clear Local Data calls this, behind
 * clearGuard (typed DELETE when anything is waiting). A shop switch no longer
 * does: it keeps the previous shop's ops instead (see shopSwitch.js).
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

/**
 * Every op, oldest first, THROWING when the outbox cannot be read. allOps()
 * returns [] on failure, which a shop switch must not mistake for "nothing
 * waiting".
 */
export async function readAllOpsStrict() {
  const db = await getDb();
  if (!db) throw new LocalWriteError('no-db');
  const all = await db.getAll('outbox');
  return all.sort(byQueueOrder);
}

/**
 * Tag every op that has no tenantId yet. These were written before tagging
 * existed. Up to now every detected shop switch wiped the outbox, so an
 * untagged op was written by the shop whose cache is on this computer
 * (`fallbackOwner`, the cacheTenantId), unless its payload names a tenant,
 * which wins. With neither it stays untagged: kept, never sent automatically.
 *
 * THROWS if the outbox cannot be read or written.
 * @returns {Promise<number>} how many ops were tagged
 */
export async function adoptUntaggedOps(fallbackOwner) {
  const db = await getDb();
  if (!db) throw new LocalWriteError('no-db');
  const all = await db.getAll('outbox');
  const todo = all
    .filter((op) => !op?.tenantId)
    .map((op) => ({ op, owner: payloadTenant(op) || fallbackOwner || null }))
    .filter((x) => x.owner);
  if (!todo.length) return 0;
  const tx = db.transaction('outbox', 'readwrite');
  tx.done.catch(() => {});
  await Promise.all([...todo.map(({ op, owner }) => tx.store.put({ ...op, tenantId: owner })), tx.done]);
  return todo.length;
}

/** Ops that carry a bill: a queued sale. Everything else is "another change". */
const BILL_OPS = new Set(['process_sale']);
export const isBillOp = (op) => BILL_OPS.has(op?.table);

/**
 * What is waiting in the outbox, in the terms the cashier needs.
 *
 *   { total, failed, bills, failedBills,
 *     mine, mineBills, otherShop, otherShopBills, mineRows }
 *
 * total/bills/failed count EVERY op on this computer (Clear Local Data deletes
 * all of them). mine* are the signed-in shop's own ops (`owner`, default the
 * active one), the ones that will be sent now. otherShop* are kept for another
 * shop (or an unknown one) and are not sent under this login.
 *
 * `failed` are ops the sync engine has given up on (status FAILED after
 * MAX_NON_NETWORK_ATTEMPTS refusals by the server). They stay in the outbox
 * and are retried on every sync, but they will not go through on their own.
 * (Not a bill's update that matches no bill: that waits for Retry All.)
 *
 * THROWS if the outbox cannot be read. Unlike allOps(), an unreadable outbox
 * must not look like an empty one here: Clear Local Data asks this question
 * before wiping, and "could not look" is not "nothing to lose".
 */
export async function outboxSummary(owner = _activeOwner) {
  const db = await getDb();
  if (!db) throw new LocalWriteError('no-db');
  const all = await db.getAll('outbox');
  return { ...summariseOps(all, owner), mineRows: all.filter((op) => opBelongsTo(op, owner)) };
}

/** The counting behind outboxSummary, for a list already read. */
export function summariseOps(all, owner = _activeOwner) {
  const out = {
    total: all.length, failed: 0, bills: 0, failedBills: 0,
    mine: 0, mineBills: 0, mineFailed: 0, mineFailedBills: 0,
    otherShop: 0, otherShopBills: 0,
  };
  for (const op of all) {
    const bill = isBillOp(op);
    const mine = opBelongsTo(op, owner);
    if (bill) out.bills += 1;
    if (mine) { out.mine += 1; if (bill) out.mineBills += 1; }
    else { out.otherShop += 1; if (bill) out.otherShopBills += 1; }
    if (op?.status === 'FAILED') {
      out.failed += 1;
      if (bill) out.failedBills += 1;
      if (mine) { out.mineFailed += 1; if (bill) out.mineFailedBills += 1; }
    }
  }
  return out;
}
