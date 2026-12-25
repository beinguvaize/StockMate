/**
 * offline/syncEngine.js
 * Sync engine: pushes the outbox to Supabase and pulls remote deltas into IndexedDB.
 *
 * Design:
 *  - Never throws — all errors are caught and logged.
 *  - Module-level `isSyncing` flag prevents concurrent runs.
 *  - startSync() / stopSync() manage the 5-min interval + online listener.
 */

import { supabase, restRpc, restInsert, restUpdate } from '../supabase.js';
import { allOps, removeOp, bumpAttempts, getActiveOwner, activeShopId, opBelongsTo } from './outbox.js';
import { putRecords, getMeta, setMeta, pruneCache } from './cache.js';
import { DEVICE_TABLES, NO_DELTA } from './tiers.js';
import { classifyError } from '../errorCodes.js';
import { readLane } from '../readLane.js';

// Hard ceiling per network call during sync. supabase-js's auth queue can
// deadlock on a stuck token refresh and hang a .from()/.rpc() call forever —
// which froze isSyncing=true, greyed out Sync Now, and left the outbox
// pending count stuck. Every sync call is either a timeout-guarded rest*
// helper or wrapped in this.
const SYNC_CALL_TIMEOUT_MS = 15000;
const withTimeout = (promise, ms = SYNC_CALL_TIMEOUT_MS, label = 'sync call') =>
  Promise.race([
    promise,
    new Promise((_, reject) =>
      setTimeout(() => reject(new Error(`${label} timed out after ${ms}ms`)), ms)),
  ]);

// ─── Config ──────────────────────────────────────────────────────────────────

/**
 * What bulkSync downloads and stores: tiers.js DEVICE_TABLES, the single
 * source of truth. Online-only tables are not here (except the one tiers.js
 * still holds back, with its reason). Every one carries tenant_id.
 */
export const SYNCED_TABLES = DEVICE_TABLES;

/**
 * What the delta pull asks for: the synced tables that carry updated_at,
 * which pullOne filters on. tiers.js NO_DELTA says which do not, and why.
 */
export const DELTA_TABLES = SYNCED_TABLES.filter((t) => !NO_DELTA.includes(t));

// Default off. UI toggles auto-sync via startSync({ intervalMs }).
const DEFAULT_AUTO_INTERVAL_MS = 10 * 60 * 1000; // 10 minutes
const MAX_NON_NETWORK_ATTEMPTS = 5;

// ─── State ───────────────────────────────────────────────────────────────────

let isSyncing = false;
let _intervalId = null;
let _onlineHandler = null;

// ─── Helpers ─────────────────────────────────────────────────────────────────

function isNetworkError(err) {
  if (!err) return false;
  const msg = (err.message || '').toLowerCase();
  return (
    msg.includes('network') ||
    msg.includes('failed to fetch') ||
    msg.includes('fetch error') ||
    msg.includes('networkerror') ||
    !navigator.onLine
  );
}

/** The row a queued entry makes when it is sent: a bill, or an insert's own row. */
const rowMadeBy = (op) => (op.table === 'process_sale' ? `sales ${op.payload?.p_id}`
  : op.type === 'insert' ? `${op.table} ${op.payload?.id}` : null);

/** The rows still to be made by `ops`. */
export const rowsToCome = (ops) => new Set(ops.map(rowMadeBy).filter(Boolean));

/**
 * Must this update match a row to be done? A bill's, always; any other only
 * while the entry that makes its row is still queued. The rest: as sent.
 */
export const mustMatchRow = (op, toCome) => op.table === 'sales' || toCome.has(`${op.table} ${op.payload?.id}`);

// restUpdate's words (lib/supabase.js) for an update that matched nothing.
const NO_ROW = /^No matching row was updated/;

// ─── Push outbox → Supabase ──────────────────────────────────────────────────

/**
 * Send the signed-in shop's queued ops. An op that belongs to another shop
 * (or to no known shop) is SKIPPED: not sent, not failed, not deleted. It is
 * kept for when that shop signs in again. The owner is re-read per op so a
 * sign-out mid-push stops sending at once.
 *
 * @returns {Promise<{ sent: number, skipped: number }>}
 */
export async function pushOutbox() {
  const result = { sent: 0, skipped: 0 };
  if (!supabase) return result;
  try {
    const ops = await allOps();
    const billsNotSent = new Set();
    const toCome = rowsToCome(ops.filter((op) => opBelongsTo(op, getActiveOwner())));
    for (const op of ops) {
      if (!opBelongsTo(op, getActiveOwner())) {
        result.skipped += 1;
        continue;
      }
      // Its bill was refused a moment ago: there is nothing to update yet.
      // Kept, and not counted as a try of its own.
      if (op.table === 'sales' && op.type === 'update' && billsNotSent.has(op.payload?.id)) continue;
      // Given up on: the server kept having no such bill for this login, and
      // the bill is not waiting here either. Sent again only when asked
      // (Retry All or Replay in Sync Diagnostics).
      if (op.table === 'sales' && op.type === 'update' && op.status === 'FAILED'
        && NO_ROW.test(op.lastError || '') && !toCome.has(`sales ${op.payload?.id}`)) continue;
      try {
        // rest* helpers hit PostgREST directly with their own timeout guard —
        // never the supabase-js auth queue (which can deadlock and hang sync).
        // `res`, not `result`: the same name here shadowed the summary above,
        // so `sent` was never counted (and the cycle now reads it).
        let res;
        if (op.type === 'rpc') {
          // op.table holds the RPC function name (e.g. "process_sale")
          res = await withTimeout(restRpc(op.table, op.payload), SYNC_CALL_TIMEOUT_MS, `rpc ${op.table}`);
        } else if (op.type === 'insert') {
          res = await withTimeout(restInsert(op.table, op.payload), SYNC_CALL_TIMEOUT_MS, `insert ${op.table}`);
        } else if (op.type === 'update') {
          // expectRow: an update that matched no row is not done. It stays
          // queued with that reason instead of being dropped as sent.
          res = await withTimeout(restUpdate(op.table, op.payload, { id: op.payload.id }, { expectRow: mustMatchRow(op, toCome) }), SYNC_CALL_TIMEOUT_MS, `update ${op.table}`);
        } else if (op.type === 'delete') {
          res = await withTimeout(
            restUpdate(op.table, { deleted_at: new Date().toISOString() }, { id: op.payload.id }),
            SYNC_CALL_TIMEOUT_MS, `delete ${op.table}`);
        }

        if (res?.error) {
          throw res.error;
        }

        await removeOp(op.opId);
        toCome.delete(rowMadeBy(op));
        result.sent += 1;
      } catch (err) {
        console.warn(`[offline/sync] push failed for op ${op.opId} (${op.type} ${op.table}):`, err);
        if (op.table === 'process_sale') billsNotSent.add(op.payload?.p_id);
        // Its row is still to come from this queue: wait, and use up no try.
        if (op.type === 'update' && NO_ROW.test(err?.message || '') && toCome.has(`${op.table} ${op.payload?.id}`)) continue;

        if (isNetworkError(err)) {
          // Don't burn an attempt for transient network failures — we'll
          // retry when back online. Just mark PROCESSING with the error.
          await bumpAttempts(op.opId, {
            lastError: String(err.message || err),
            status: 'PENDING',
          });
          break;
        }

        // Non-network error: bump attempts, mark FAILED if we've hit the
        // ceiling so the UI can surface it for manual intervention.
        // lastCode: the support code of the server's refusal (errorCodes.js,
        // e.g. DB-02 for "Only the shop owner can delete ..."), shown beside
        // the reason in Sync Diagnostics as SYNC-03 · <code>.
        const updatedAttempts = (op.attempts || 0) + 1;
        const failed = updatedAttempts > MAX_NON_NETWORK_ATTEMPTS;
        await bumpAttempts(op.opId, {
          lastError: String(err.message || err.details || err),
          lastCode: classifyError(err).code,
          status: failed ? 'FAILED' : 'PENDING',
        });
        if (failed) {
          console.error(
            `[offline/sync] op ${op.opId} exceeded ${MAX_NON_NETWORK_ATTEMPTS} attempts → FAILED.`
          );
        }
      }
    }
  } catch (err) {
    console.error('[offline/sync] pushOutbox threw unexpectedly:', err);
  }
  return result;
}

// ─── Pull deltas ← Supabase ──────────────────────────────────────────────────

// Tables are pulled in parallel batches — sequentially, a slow/erroring
// table ate its full timeout before the next started, so one cycle over
// 40+ tables could take many minutes with isSyncing stuck true (blocking
// every manual Sync Now in the meantime).
const PULL_BATCH = 8;
const PULL_TIMEOUT_MS = 8000;

/** Rows per delta request (PostgREST's usual max-rows). */
const PULL_LIMIT = 1000;
/** Requests one table may make in one cycle; the rest waits for the next. */
const PULL_MAX_REQUESTS = 10;

const newestTs = (rows) => rows.reduce((m, r) => (r?.updated_at && r.updated_at > m ? r.updated_at : m), '');

/**
 * One table's delta, for ONE shop. true when it was read (rows or none),
 * false on any failure.
 *
 * Filtered by tenant_id. RLS alone let a user who belongs to two shops pull
 * the other shop's rows onto this computer, where the screens then read them.
 * A row of another shop that still comes back is dropped, not stored.
 *
 * More than PULL_LIMIT rows: it keeps going in this cycle (up to
 * PULL_MAX_REQUESTS requests), and the watermark only moves to a point every
 * row at or before which is stored. Rows sharing the page's newest
 * updated_at (one transaction stamps them all alike) may continue past the
 * page, so that timestamp is read on its own, in id order, before the
 * watermark passes it: "updated_at > newest" would skip the rest for good.
 * Stopped by the cap, the watermark stays where it safely is and the next
 * cycle carries on. A failed read never moves it.
 */
async function pullOne(table, shop) {
  const metaKey = `lastSync:${table}`;
  const stillShop = () => activeShopId() === shop;
  try {
    let since = (await getMeta(metaKey)) || '1970-01-01T00:00:00.000Z';
    let requests = 0;
    const read = async (build) => {
      requests += 1;
      const { data, error } = await withTimeout(
        build(supabase.from(table).select('*').eq('tenant_id', shop)),
        PULL_TIMEOUT_MS, `pull ${table}`);
      if (error) throw error;
      const all = Array.isArray(data) ? data : [];
      const rows = all.filter((r) => r?.tenant_id === shop);
      if (rows.length !== all.length) {
        console.warn(`[offline/sync] ${table}: dropped ${all.length - rows.length} row(s) of another shop`);
      }
      // Signed out or another shop signed in meanwhile: store nothing more.
      if (!stillShop()) throw new Error('the signed-in shop changed during the pull');
      if (rows.length) await putRecords(table, rows);
      return { full: all.length === PULL_LIMIT, rows };
    };

    while (requests < PULL_MAX_REQUESTS) {
      const page = await read((q) => q.gt('updated_at', since)
        .order('updated_at', { ascending: true }).limit(PULL_LIMIT));
      const top = newestTs(page.rows);
      if (!page.full) {
        if (top) await setMeta(metaKey, top);
        return true;
      }
      // A full page: drain every row stamped `top` before passing it.
      let lastId = null;
      let drained = false;
      while (requests < PULL_MAX_REQUESTS) {
        const tie = await read((q) => {
          let t = q.eq('updated_at', top);
          if (lastId != null) t = t.gt('id', lastId);
          return t.order('id', { ascending: true }).limit(PULL_LIMIT);
        });
        if (tie.rows.length) lastId = tie.rows[tie.rows.length - 1].id;
        if (!tie.full) { drained = true; break; }
      }
      if (!drained) break;
      since = top;
      await setMeta(metaKey, since);
    }
    console.info(`[offline/sync] ${table}: more rows than one cycle reads; the next cycle continues from the watermark`);
    return true;
  } catch (err) {
    console.warn(`[offline/sync] pullDeltas failed for table "${table}":`, err?.message || err);
    return false;
  }
}

/**
 * Desktop's first fill belongs to bulkSync. BulkSyncSplash runs it once per
 * shop on this computer, mounted by AppLayout under exactly this condition
 * (window.electron.isElectron, a shop signed in). Until it has finished, a
 * delta pull has no watermarks, so it read every table from 1970 at the same
 * moment bulkSync was reading the same tables whole: the shop's data
 * downloaded twice on the first launch. Web local-first shops have no splash
 * and are not affected.
 */
const bulkOwnsFirstFill = () => typeof window !== 'undefined' && !!window.electron?.isElectron;

/**
 * @returns {Promise<{ ran: boolean, ok: boolean, failed: string[], owner: string|null }>}
 *   ran: false when nothing was asked (no client, no shop signed in yet, or
 *   desktop's first fill is still bulkSync's). ok: every table was read.
 *   owner: the signed-in shop for the WHOLE pull -- null when it was not set
 *   at the start or changed before the end. Failures are logged per table by
 *   pullOne and leave that table's watermark where it was.
 */
export async function pullDeltas() {
  if (!supabase) return { ran: false, ok: false, failed: [], owner: null };
  // No shop signed in yet. The sync loop's first cycle starts before sign-in
  // resolves (OfflineContext mounts first); a pull then would run under a
  // session nobody has confirmed, and RLS answers a missing one with empty
  // lists and no error. Sign-in sets the owner and calls syncNow itself
  // (AuthContext prepareShopForSignIn), so the pull runs then, once, as
  // that shop. Signed out: nothing to pull for.
  const owner = getActiveOwner();
  // The shop filter needs a shop: an account with no shop pulls nothing.
  const shop = activeShopId();
  if (!owner || !shop) {
    console.info(owner
      ? '[offline/sync] delta pull skipped: this account has no shop'
      : '[offline/sync] delta pull skipped: no shop signed in yet');
    return { ran: false, ok: true, failed: [], owner: null };
  }
  // Once per shop: clear rows of other shops and of online-only tables that
  // earlier versions stored. The cache only, never the outbox. A failure is
  // logged and retried next time; the reads filter by shop meanwhile.
  try {
    const pruned = await pruneCache(shop);
    if (pruned.ran) console.info(`[offline/sync] local copy tidied: ${pruned.removed} row(s) of other shops or online-only tables removed`);
  } catch (err) {
    console.error('[offline/sync] could not tidy the local copy (will retry):', err);
  }
  if (bulkOwnsFirstFill() && !(await isBulkSyncDone())) {
    console.info('[offline/sync] delta pull skipped: the one-time download (bulkSync) has not finished on this computer yet');
    return { ran: false, ok: true, failed: [], owner: null };
  }
  const failed = [];
  for (let i = 0; i < DELTA_TABLES.length; i += PULL_BATCH) {
    const batch = DELTA_TABLES.slice(i, i + PULL_BATCH);
    const results = await Promise.allSettled(batch.map((t) => pullOne(t, shop)));
    results.forEach((r, k) => { if (r.status !== 'fulfilled' || r.value !== true) failed.push(batch[k]); });
  }
  return { ran: true, ok: failed.length === 0, failed, owner: getActiveOwner() === owner ? owner : null };
}

// ─── Bulk pull-down (one-shot after first online sign-in) ────────────────────
//
// `bulkSync` walks every tenant table in SYNCED_TABLES and copies the full
// row set into IndexedDB. Runs ONCE after a fresh sign-in so subsequent
// launches can render every tab from cache without a single network call.
// Subsequent runs of `pullDeltas` keep the cache fresh.
//
// onProgress({ table, done, total }) — UI hook for the splash screen.

const PAGE_SIZE = 1000;

export async function bulkSync(tenantId, onProgress) {
  if (!supabase || !tenantId) return { ok: false, error: 'missing tenant' };

  const tables = SYNCED_TABLES;
  let done = 0;
  const errors = [];

  for (const table of tables) {
    try {
      let from = 0;
      // Newest updated_at over ALL pages, written only once the last page is
      // in. It used to be written per page, so the table ended on the LAST
      // page's newest row (pages do not come in updated_at order): the
      // watermark went backwards and the next delta pull re-read up to 1000
      // rows bulkSync had just stored. And a table that failed on page 3 kept
      // page 2's watermark, so the delta pull skipped the rows it never got.
      let maxTs = '';
      // Page through to handle tenants with many invoices/sales/etc. Always
      // filtered by the shop: every synced table has tenant_id. (An unfiltered
      // retry used to run on any error naming a "column"; it stored whatever
      // RLS showed, other shops included, and reported the table as done.)
      while (true) {
        // Ordered by id so OFFSET paging neither skips nor repeats a row.
        const q = supabase.from(table).select('*').eq('tenant_id', tenantId)
          .order('id', { ascending: true }).range(from, from + PAGE_SIZE - 1);
        // A failure is this table's failure: reported, and no watermark, so
        // the delta pull reads it from the start.
        const { data, error } = await withTimeout(q, SYNC_CALL_TIMEOUT_MS, `bulk ${table}`);
        if (error) throw error;
        if (!data || !data.length) break;
        const rows = data.filter((r) => r?.tenant_id === tenantId);
        if (rows.length !== data.length) {
          console.warn(`[bulkSync] ${table}: dropped ${data.length - rows.length} row(s) of another shop`);
        }
        await putRecords(table, rows);
        maxTs = rows.reduce(
          (m, r) => (r?.updated_at && r.updated_at > m ? r.updated_at : m), maxTs
        );
        if (data.length < PAGE_SIZE) break;
        from += PAGE_SIZE;
      }
      // advance watermark to newest updated_at if column exists
      if (maxTs) await setMeta(`lastSync:${table}`, maxTs);
    } catch (err) {
      errors.push({ table, error: String(err.message || err) });
      console.warn(`[bulkSync] ${table} failed:`, err);
    } finally {
      done += 1;
      if (typeof onProgress === 'function') {
        try { onProgress({ table, done, total: tables.length }); } catch (_) {}
      }
    }
  }

  // Mark as complete — used by the splash to skip on subsequent launches.
  await setMeta('bulkSyncCompletedAt', new Date().toISOString());
  return { ok: true, errors };
}

export async function isBulkSyncDone() {
  const ts = await getMeta('bulkSyncCompletedAt');
  return !!ts;
}

// ─── Orchestration ───────────────────────────────────────────────────────────

/**
 * Run a full sync cycle: push outbox, then pull deltas.
 *
 * Single-flight with follow-up: if a cycle is already running, the call
 * doesn't silently no-op (that made "Sync Now" claim success while newly
 * queued ops sat untouched) — it schedules one follow-up cycle after the
 * current one and resolves when that finishes, so the caller's ops are
 * guaranteed a push attempt.
 */
let _running = null;
let _followUp = false;
let _wake = null;        // set while the table checks wait for the Dashboard's figures

/**
 * One push + pull. `prev` is the cycle that just ran in the same syncNow, set
 * only for a follow-up.
 *
 * A follow-up exists to give ops queued mid-cycle their push. Its pull is
 * skipped when that push sent nothing and the pull a moment ago read every
 * table: nothing changed from this computer since, so it would ask all the
 * same tables again for nothing. Every launch hit this -- the sync loop's
 * first cycle and the sign-in sync (AuthContext) arrive together. When the
 * follow-up DID send something, the last pull missed a table, or that pull
 * did not run entirely as the shop signed in now, it pulls.
 */
/**
 * Screens that wait on a queued write (the client account's "Deleting…"
 * receipt) are told when a cycle has finished, push and pull, so they read the
 * outbox again: an op gone from it was sent, one still there may carry the
 * server's refusal. Sends no request of its own.
 */
const _cycleListeners = new Set();
export function onSyncCycle(fn) {
  _cycleListeners.add(fn);
  return () => { _cycleListeners.delete(fn); };
}
function tellCycleDone() {
  for (const fn of _cycleListeners) {
    try { fn(); } catch (err) { console.error('[offline/sync] a cycle listener failed:', err); }
  }
}

async function _cycle(prev = null, alreadyPushed = false) {
  isSyncing = true;
  try {
    const pushed = alreadyPushed ? null : await pushOutbox();
    // ...and only if that pull ran start to finish as the shop signed in NOW.
    const pullJustRan = !!(prev?.pull?.ran && prev.pull.ok && prev.pull.owner
      && prev.pull.owner === getActiveOwner());
    const pull = (prev && pullJustRan && !pushed?.sent)
      ? { ran: false, ok: true, failed: [], owner: null, reusedPrev: true }
      : await pullDeltas();
    return { ts: new Date().toISOString(), pull };
  } catch (err) {
    console.error('[offline/sync] sync cycle threw unexpectedly:', err);
    return { ts: null, pull: null };
  } finally {
    isSyncing = false;
    tellCycleDone();
  }
}

/**
 * One flush at a time ACROSS TABS, not just within one.
 *
 * `_running` only makes this single-flight inside one JavaScript context,
 * which was enough while the outbox was desktop-only: an Electron app is one
 * window. On the web two tabs of the same shop are ordinary, they share one
 * IndexedDB, and each would run its own loop over the same outbox — so the
 * same op gets pushed twice.
 *
 * 20261012 made a replayed op a no-op rather than a FAILED one, so the cost of
 * that is now wasted requests rather than a double-charged customer. Wasted
 * requests at a counter are still worth not making, and `adjust_inventory_atomic`
 * is NOT yet replay-safe, so a duplicate flush can still double an adjustment.
 *
 * Web Locks is the right primitive: the lock is released automatically if the
 * tab is closed or crashes mid-flush, which a localStorage mutex is not. Where
 * it is missing (older Safari, some WebViews) the behaviour is exactly what it
 * was before — in-context single-flight only — rather than a half-built mutex
 * nobody can reason about.
 */
export function withSyncLock(fn, locksImpl) {
  const locks = locksImpl
    ?? ((typeof navigator !== 'undefined' && navigator.locks) || null);
  if (!locks?.request) return fn();
  // ifAvailable: a tab that cannot get the lock does NOT queue behind the one
  // that has it. The holder is already flushing the same shared outbox, so
  // waiting would only schedule a redundant second pass.
  return locks.request('stockmate-sync', { ifAvailable: true }, async (lock) => {
    if (!lock) return null;        // another tab is flushing; nothing to do
    return fn();
  });
}

/** Send what is waiting, now. Screens waiting on a queued write are told. */
async function _pushOnly() {
  isSyncing = true;
  try { await pushOutbox(); } finally { isSyncing = false; tellCycleDone(); }
}

/** withSyncLock, but wait for another tab to finish instead of giving up. */
async function whenLockFree(fn) {
  for (;;) {
    let got = false;
    const res = await withSyncLock(() => { got = true; return fn(); });
    if (got) return res;
    await new Promise((r) => setTimeout(r, 250));
  }
}

/**
 * The Dashboard is opening: waiting bills go at once, and the table checks
 * (one request per table) start when its figures have answered.
 *
 * Nothing waits for this but the checks. Any call to syncNow meanwhile -- a
 * bill was saved, the shop signed in, the network came back -- sends the
 * outbox straight away, sooner than before, when it waited for a round of
 * checks to end. The cross-tab lock is NOT held while waiting, so another
 * tab's bills are not kept back either.
 */
async function _billsThenChecks(figures) {
  let open = false;
  figures.then(() => { open = true; _wake?.(); });
  let got = false;
  await withSyncLock(() => { got = true; return _pushOnly(); });
  if (!got) return null;          // another tab is syncing the same outbox
  while (!open) {
    if (_followUp) { _followUp = false; await whenLockFree(_pushOnly); continue; }
    await new Promise((r) => { _wake = r; });
    _wake = null;
  }
  return whenLockFree(() => {
    const allSent = !_followUp;   // else a call came since the last push: push again first
    _followUp = false;
    return _syncRounds(allSent);
  });
}

/** One cycle, and one more for each round of calls that came meanwhile. */
async function _syncRounds(alreadyPushed = false) {
  let last = await _cycle(null, alreadyPushed);
  while (_followUp) {
    _followUp = false;
    // A skipped pull carries the earlier pull forward: a third cycle still
    // knows a complete pull ran moments ago.
    const next = await _cycle(last);
    last = next.pull?.reusedPrev ? { ...next, pull: last.pull } : next;
  }
  return last.ts;
}

export async function syncNow() {
  if (_running) {
    _followUp = true;
    _wake?.();
    return _running;
  }
  const figures = readLane.figures();
  _running = figures ? _billsThenChecks(figures) : withSyncLock(() => _syncRounds());
  try {
    return await _running;
  } finally {
    _running = null;
  }
}

/**
 * Start the sync loop:
 *  1. Run syncNow() immediately.
 *  2. Schedule syncNow() every 5 minutes.
 *  3. Run syncNow() whenever the browser comes back online.
 *
 * Safe to call multiple times — clears any existing interval/listener first.
 *
 * @param {function} [onSyncComplete] - optional callback(isoTimestamp) after each successful sync
 */
export function startSync(onSyncComplete, opts = {}) {
  stopSync(); // clear any previous handles

  const run = async () => {
    const ts = await syncNow();
    if (ts && typeof onSyncComplete === 'function') {
      try { onSyncComplete(ts); } catch (_) {}
    }
  };

  // Immediate first sync (bootstrap cache).
  run();

  // Auto-sync interval (opts.intervalMs > 0 to enable). Caller decides
  // — UI persists user toggle in localStorage and passes 10 min when on.
  const intervalMs = Number(opts.intervalMs) || 0;
  if (intervalMs > 0) {
    _intervalId = setInterval(run, intervalMs);
  }

  // Auto-sync when network restored (cheap, useful).
  _onlineHandler = () => run();
  window.addEventListener('online', _onlineHandler);
}

export const AUTO_SYNC_INTERVAL_MS = DEFAULT_AUTO_INTERVAL_MS;

/**
 * Stop the sync loop (interval + online listener).
 */
export function stopSync() {
  if (_intervalId !== null) {
    clearInterval(_intervalId);
    _intervalId = null;
  }
  if (_onlineHandler !== null) {
    window.removeEventListener('online', _onlineHandler);
    _onlineHandler = null;
  }
}

/** Expose isSyncing for UI polling */
export function getSyncing() {
  return isSyncing;
}
