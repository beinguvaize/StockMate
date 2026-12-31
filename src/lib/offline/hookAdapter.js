/**
 * hookAdapter.js
 * Thin helpers used by data hooks (useInventory / useSales / usePeople /
 * usePurchases) so they degrade gracefully when supabase is unreachable.
 *
 * Pattern:
 *   const rows = await fetchWithCache('products', () =>
 *     supabase.from('products').select('*').is('deleted_at', null).eq('tenant_id', tid).is('deleted_at', null)
 *   );
 *
 * Behaviour:
 *   - Try the network query.
 *   - On success → cache rows + return them.
 *   - On failure → return the cached rows for that table (last good snapshot).
 *
 * Outbox helper:
 *   await queueMutation({ table, type, payload }) — for writes that should
 *   replay when the user taps "Sync Now".
 */

import { putRecords, getRecords, removeRecord } from './cache.js';
import { enqueueAll, allOps, LocalWriteError, isLocalWriteError, isBillOp } from './outbox.js';
import { touchMaxSeen, clockMovedBack } from './authGuard.js';
import { localFirstEnabled, outboxEnabled, isElectron as detectElectron } from './mode.js';
import { isTransportFailure } from '../writeOutcome.js';
import { readStore } from '../readStore.js';
import { neverStored } from './tiers.js';
import { readList, noteLocalEdit } from './listSeal.js';
import { startListRead, noteReadBack } from './listOrder.js';
import { ONLINE_READ_TIMEOUT_MS, offlineError, timeoutError } from '../needsInternet.js';

/**
 * Cache-first read. Returns the cached snapshot SYNCHRONOUSLY from IDB so
 * the hook can render immediately, then kicks the network fetch in the
 * background; when that completes the caller is notified via the
 * `onRefresh` callback so it can `setState` with the new rows.
 *
 * Web: passes straight through to the network — no cache layer.
 *
 *   const cached = await readCacheThenRevalidate(
 *     'products',
 *     () => supabase.from('products').select('*').is('deleted_at', null).eq('tenant_id', tid),
 *     (fresh) => setProducts(fresh),
 *   );
 *   setProducts(cached);  // instant render
 */
export async function readCacheThenRevalidate(table, queryFn, onRefresh, opts = null) {
  if (!localFirstEnabled()) {
    // The web's shared store (lib/tableStore.js): one copy per user, shop and
    // list, reused by the next screen that opens and confirmed in the
    // background. Only for callers that name their list and shop, only for
    // the signed-in user's current shop, never for an online-only table.
    if (opts?.key && opts?.tenantId && readStore.handles(opts.tenantId, table)) {
      return readStore.read(opts.key, {
        table, tenantId: opts.tenantId, fetch: queryFn, reuse: opts.reuse === true,
        owner: opts.owner || null, onRefresh, delta: opts.delta || null,
      });
    }
    // Server-first: skip the cache and block until the network resolves, so
    // the hook contract is exactly what it was before any of this existed.
    // This is still the path for every web tenant not in the rollout.
    const run = async () => {
      const res = await queryFn();
      if (res?.error) throw res.error;
      return Array.isArray(res?.data) ? res.data : [];
    };
    try {
      return await run();
    } catch (err) {
      // First-load races (auth token mid-refresh, momentary network blip)
      // used to settle the hook on an empty list with no retry — the page
      // stayed blank until a manual refresh. Retry once after a beat, and
      // if that also fails push the data in via onRefresh when it recovers.
      console.warn(`[hookAdapter] ${table} web fetch failed, retrying:`, err?.message || err);
      try {
        await new Promise((r) => setTimeout(r, 1200));
        return await run();
      } catch (err2) {
        console.warn(`[hookAdapter] ${table} web retry failed:`, err2?.message || err2);
        if (typeof onRefresh === 'function') {
          setTimeout(async () => {
            try { onRefresh(await run()); } catch (_) { /* stays empty */ }
          }, 4000);
        }
        return [];
      }
    }
  }

  // Online-only table (tiers.js): no local copy to show. Server, or the error.
  if (neverStored(table)) return readOnlineOnly(table, queryFn).then((r) => r.data);

  // Desktop: cache wins. Background revalidate.
  const cached = await getRecords(table);

  /**
   * Rows written locally that the server has not seen yet.
   *
   * A sale rung up offline is cached optimistically AND queued in the outbox.
   * The cache keeps it, but the revalidate below used to hand `onRefresh` the
   * SERVER's rows verbatim — and the server does not have that sale yet, so the
   * hook's state lost it and the sale vanished from history the moment the
   * connection flickered. It reappeared only after a sync, which looks exactly
   * like a lost bill to whoever rang it up.
   *
   * Matching on the outbox rather than merging the whole cache is deliberate:
   * a row genuinely deleted on the server must still disappear.
   */
  const pendingIds = async (pick = (ops) => ops) => {
    try {
      const ops = pick(await allOps());
      const ids = new Set();
      for (const op of ops) {
        if (op?.table === table && op?.payload?.id) ids.add(op.payload.id);
        // A queued RPC carries its row id under the function's own parameter
        // name, not `id` — process_sale writes a sales row as p_id.
        if (table === 'sales' && op?.table === 'process_sale' && op?.payload?.p_id) {
          ids.add(op.payload.p_id);
        }
        // ...and the invoice the server will write for a client's bill
        // ('INV-' + p_id, lib/waitingInvoice). Only a row this device cached
        // itself is put back (see `unsynced` below), so a bill with no
        // waiting invoice adds nothing.
        if (table === 'invoices' && op?.table === 'process_sale' && op?.payload?.p_id && op?.payload?.p_shop_id) {
          ids.add(`INV-${op.payload.p_id}`);
        }
      }
      return ids;
    } catch (err) {
      console.warn('[hookAdapter] could not read outbox:', err?.message || err);
      return new Set();
    }
  };

  // Rows MADE here that were waiting when this read began. One sent while the
  // server was working out its answer has left the outbox, but is not in that
  // answer. Only new rows: a row the server already had and no longer gives was
  // deleted, and one this device was deleting must not come back either.
  const newBefore = pendingIds((ops) => {
    const going = new Set(ops.filter((op) => op?.type === 'delete' || op?.payload?.deleted_at).map((op) => op.payload?.id));
    return ops.filter((op) => (op?.type === 'insert' || op?.table === 'process_sale') && !going.has(op.payload?.id ?? op.payload?.p_id));
  });

  // Fire-and-forget revalidation. If offline or the query fails we keep
  // the cached snapshot — never blank the UI.
  (async () => {
    if (typeof navigator !== 'undefined' && navigator.onLine === false) return;
    // Reads overlap: an answer never undoes a later one, nor a row read back
    // since it was asked (listOrder.js).
    const turn = startListRead(table, opts);
    try {
      // The whole list, or proof that the copy already is it (listSeal.js).
      const res = await readList({ table, query: queryFn, opts, scope: readStore.scope });
      if (res?.error) throw res.error;
      const { late, store } = turn.answered(Array.isArray(res?.data) ? res.data : [], res.store);
      if (store.length) {
        try { await putRecords(table, store); } catch (_) {}
      }
      if (!late) res.seal().catch((err) => console.warn(`[hookAdapter] ${table}: not sealed:`, err?.message || err));
      if (typeof onRefresh === 'function') {
        // Put back anything still waiting in the outbox, so a local sale is not
        // erased from the screen by a refresh that happened before it synced.
        const pending = await pendingIds();
        const sentMeanwhile = await newBefore;
        const waiting = pending.size || sentMeanwhile.size;
        // Read again: a bill saved since this read began is not in `cached`.
        const copyNow = new Map((waiting ? await getRecords(table) : []).map((r) => [r?.id, r]));
        // Taken last, with nothing awaited after it: it is what is newest now.
        const rows = turn.toShow();
        if (!rows) return;
        let merged = rows;
        if (waiting) {
          const onServer = new Set(rows.map((r) => r?.id));
          const known = new Map([...cached.map((r) => [r?.id, r]), ...copyNow]);
          // Already sent: only if this device still has it. A bill voided since
          // was taken out of the copy.
          const unsynced = [...known.values()].filter((r) => !onServer.has(r?.id)
            && (pending.has(r?.id) || (sentMeanwhile.has(r?.id) && copyNow.has(r?.id))));
          if (unsynced.length) merged = [...unsynced, ...rows];
        }
        try { onRefresh(merged); } catch (_) {}
      }
    } catch (err) {
      // Network or RLS error → keep the cache. Don't surface — UI already
      // rendered the cached rows.
      console.warn(`[hookAdapter] ${table} revalidate failed:`, err?.message || err);
    } finally {
      turn.end();
    }
  })();

  return cached;
}

/**
 * Re-exported so the twenty-odd callers outside this file keep working, but it
 * is no longer the gate. "Is this the desktop build" and "may we use the cache
 * and the outbox" were the same question only for as long as the web app was
 * never allowed a local database. mode.js answers the second one now; callers
 * that genuinely mean "is this Electron" -- kiosk mode, the updater, the
 * Troubleshoot menu -- still mean this.
 */
export const isElectron = detectElectron;

/**
 * Run a supabase select that returns { data, error }. Caches successful
 * results into IndexedDB. Falls back to the cached snapshot on any error
 * (network, timeout, RLS, etc).
 */
// Hard ceiling on every desktop network read. If supabase doesn't respond
// in this window we abandon it and fall back to the IDB cache. Without this,
// an offline / unreachable PostgREST hangs the loading screen indefinitely.
const NETWORK_TIMEOUT_MS = 3000;

const withTimeout = (promise, ms, label = 'request') =>
  Promise.race([
    promise,
    new Promise((_, reject) =>
      setTimeout(() => reject(new Error(`${label} timed out after ${ms}ms`)), ms)
    ),
  ]);

/**
 * An online-only table on a local-first install (tiers.js neverStored): read
 * from the server and never stored. A failure THROWS, exactly as the web path
 * does, so the screen's own "could not load" shows instead of an empty list
 * that reads as real. There is no local copy to fall back on.
 *
 * The error says which kind of miss it was, for the "needs internet" state
 * (lib/needsInternet): `offline` when there is no connection, `timeout` after
 * 15 s with no answer, otherwise the server's own error, untouched.
 */
async function readOnlineOnly(table, queryFn) {
  if (typeof navigator !== 'undefined' && navigator.onLine === false) throw offlineError();
  let timer;
  const late = new Promise((_, reject) => {
    timer = setTimeout(() => {
      console.warn(`[hookAdapter] ${table}: no answer after ${ONLINE_READ_TIMEOUT_MS} ms`);
      reject(timeoutError());
    }, ONLINE_READ_TIMEOUT_MS);
  });
  try {
    const res = await Promise.race([queryFn(), late]);
    if (res?.error) throw res.error;
    return { data: Array.isArray(res?.data) ? res.data : [], fromCache: false, error: null };
  } finally {
    clearTimeout(timer);
  }
}

/**
 * A figure that is only right with the internet (Accounts, the Dashboard's
 * cash balance and stock turnover, an employee's pay): read from the server,
 * every install, web and desktop. THROWS on any miss -- no internet, no
 * answer in 15 s, or the server refused -- so the screen shows "Needs
 * internet" or "Did not load" with the reason, never a figure from a copy.
 *
 * On a desktop install that still keeps this table (tiers.js
 * ONLINE_ONLY_STILL_STORED) the fresh rows are also written to the copy,
 * which another screen reads offline (the Day Book reads the ledger). A
 * failed copy write is logged; the figure on screen is already right.
 *
 * @returns {Promise<Array>} the rows
 */
export async function readFromServer(table, queryFn) {
  const { data } = await readOnlineOnly(table, queryFn);
  if (localFirstEnabled() && !neverStored(table) && data.length) {
    try { await putRecords(table, data); } catch (err) {
      console.warn(`[hookAdapter] ${table}: could not keep the fresh rows on this computer:`, err?.message || err);
    }
  }
  return data;
}

export async function fetchWithCache(table, queryFn) {
  // Server-first → pass through, no caching. Keeps those hooks 1:1 with
  // previous behaviour so nothing on the cashier surface changes.
  if (!localFirstEnabled()) {
    const res = await queryFn();
    if (res?.error) throw res.error;
    return { data: Array.isArray(res?.data) ? res.data : [], fromCache: false, error: null };
  }

  if (neverStored(table)) return readOnlineOnly(table, queryFn);

  // Offline short-circuit: skip the network probe entirely when the OS
  // says we're offline. Saves the 3s timeout + avoids spinner thrash.
  if (typeof navigator !== 'undefined' && navigator.onLine === false) {
    try {
      const cached = await getRecords(table);
      return { data: cached, fromCache: true, error: new Error('offline') };
    } catch (_) {
      return { data: [], fromCache: true, error: new Error('offline') };
    }
  }

  try {
    const res = await withTimeout(queryFn(), NETWORK_TIMEOUT_MS, `${table} fetch`);
    if (res?.error) throw res.error;
    const rows = Array.isArray(res?.data) ? res.data : [];
    if (rows.length) {
      try { await putRecords(table, rows); } catch (_) {/* ignore cache write fail */}
    }
    return { data: rows, fromCache: false, error: null };
  } catch (err) {
    try {
      const cached = await getRecords(table);
      return { data: cached, fromCache: true, error: err };
    } catch (_) {
      return { data: [], fromCache: true, error: err };
    }
  }
}

/**
 * Enqueue a write for later replay by the sync engine.
 * Returns the outbox opId.
 *
 * Every queued op also schedules a debounced sync (~3s) when online, so the
 * server catches up within seconds instead of waiting for the 10-min auto
 * interval — otherwise background revalidates serve stale server rows and
 * optimistic balances appear to "jump back".
 */
let _syncSoonTimer = null;
function scheduleSyncSoon() {
  if (typeof navigator !== 'undefined' && navigator.onLine === false) return;
  clearTimeout(_syncSoonTimer);
  _syncSoonTimer = setTimeout(async () => {
    try {
      const { syncNow } = await import('./syncEngine.js');
      await syncNow();
    } catch (_) {/* next auto/manual sync will retry */}
  }, 3000);
}

/**
 * Queue one write. Returns the opId ONLY once the op is on disk and has been
 * read back.
 *
 * THROWS LocalWriteError when it is not: local-first is off on this install
 * (there is no outbox to put it in), there is no database, the add failed,
 * the disk is full. It used to return null / a made-up opId in all of those
 * cases and every caller then told the user the write was queued.
 */
export async function queueMutation({ table, type = 'insert', payload }) {
  const [opId] = await queueMutations([{ table, type, payload }]);
  return opId;
}

/**
 * Queue several writes ALL OR NOTHING (one IndexedDB transaction). Used for a
 * sale: the process_sale op and its follow-up updates either all go into the
 * queue or none do.
 * @throws {LocalWriteError}
 */
export async function queueMutations(ops) {
  // No outbox unless this install bills locally. A server-first tab calling
  // this would grow an IndexedDB nothing ever flushes -- so it refuses, loudly.
  if (!outboxEnabled()) {
    console.error('[hookAdapter] queueMutation refused: local-first is off on this install', (ops || []).map((o) => o?.table));
    throw new LocalWriteError('disabled');
  }
  // Every queued write records the latest time this computer has seen (the
  // offline allowance runs on it). A bill is refused when the clock is more
  // than the slack behind it: it would be dated before bills already made.
  // Nothing already queued is touched.
  const prevSeen = await touchMaxSeen(Date.now());
  if ((ops || []).some(isBillOp) && clockMovedBack(Date.now(), prevSeen)) {
    console.error('[hookAdapter] bill refused: the clock is behind the latest time seen', { prevSeen, now: Date.now() });
    throw new LocalWriteError('clock-back');
  }
  const opIds = await enqueueAll(ops);
  scheduleSyncSoon();
  return opIds;
}

/** True only when the browser is sure there is no network. */
const definitelyOffline = () => typeof navigator !== 'undefined' && navigator.onLine === false;

/**
 * The error a screen shows when a write was neither stored on this computer
 * nor sent: the local write failed AND there is no connection. This is the one
 * case where "Not saved" is certain -- nothing left the machine.
 */
export function notSavedOfflineError(localErr) {
  const e = new LocalWriteError(localErr?.reason || 'write-failed', localErr?.cause || localErr);
  e.offline = true;
  e.message = `Not saved. ${localErr?.message || 'This computer could not store it.'} `
    + 'There is no internet connection, so it could not be sent either.';
  return e;
}

/**
 * Desktop write path, step one: try to queue.
 *
 *   const q = await queueFirst(op | [ops], 'addExpense');
 *   if (q.queued) { ...optimistic state...; return { queued: true } }
 *   if (q.stop) return q.stop;      // offline: definitely not saved
 *   // otherwise fall through to the existing server path
 *
 * - queued: the op(s) are on disk and read back.
 * - stop:   the local write failed and the browser is offline. A ready-made
 *           { success: false, error, data: null } for the caller to return.
 * - neither: the local write failed but we are online. The caller sends the
 *           write to the server instead and reports THAT result.
 * Any non-local error (a bug, not a storage failure) is rethrown.
 */
export async function queueFirst(ops, label = 'write') {
  try {
    const opIds = await queueMutations(Array.isArray(ops) ? ops : [ops]);
    return { queued: true, opIds, stop: null };
  } catch (err) {
    if (!isLocalWriteError(err)) throw err;
    console.error(`[offline] ${label}: could not store on this computer (${err.reason}):`, err);
    if (definitelyOffline()) {
      const error = notSavedOfflineError(err);
      return { queued: false, stop: { success: false, error, data: null }, error };
    }
    return { queued: false, stop: null, error: err };
  }
}

/**
 * Web path, after the server call failed with a transport error: try to keep
 * the write for replay. Returns true when it is safely queued. On false the
 * caller must return the ORIGINAL transport error (the server may have
 * committed it: UNCONFIRMED, never "Not saved").
 */
export async function queueAfterTransportFailure(ops, label = 'write') {
  try {
    await queueMutations(Array.isArray(ops) ? ops : [ops]);
    return true;
  } catch (err) {
    console.error(`[offline] ${label}: server unreachable and could not queue locally:`, err);
    return false;
  }
}

/**
 * Local-first write. On desktop the write NEVER waits for the network:
 * it is queued to the outbox and (optionally) applied to the IDB cache
 * immediately, then pushed to supabase by the sync engine (auto every
 * 10 min, on the Sync Now button, or on reconnect). On web it simply
 * runs the provided online write so web behaviour is byte-for-byte
 * unchanged. If the local write fails it sends online instead, or reports
 * "Not saved" when offline -- never `queued` for something not on disk.
 *
 *   return localFirstWrite({
 *     table: 'expenses', type: 'insert', payload: row,
 *     cacheRow: row,                      // optimistic IDB upsert (optional)
 *     onlineWrite: () => restInsert('expenses', row),   // web path
 *   });
 */
export async function localFirstWrite({ table, type = 'insert', payload, cacheRow, onlineWrite }) {
  if (!outboxEnabled()) return onlineWrite();
  const q = await queueFirst({ table, type, payload }, `localFirstWrite ${table}`);
  if (q.stop) return q.stop;
  if (!q.queued) return onlineWrite();
  if (cacheRow) {
    await noteLocalEdit(table);
    try { await putRecords(table, [cacheRow]); } catch (err) {
      console.warn(`[hookAdapter] optimistic cache write for ${table} failed (op is queued):`, err);
    }
  }
  return { success: true, queued: true, error: null };
}

/**
 * Convenience: detect whether an error is a network/offline error vs
 * a real domain error (RLS, constraint, etc).
 */
// The rule itself now lives in lib/writeOutcome.js, because the same question
// -- "did this request complete a round trip?" -- also decides what a screen is
// allowed to claim after a failed save, and two copies of it would drift.
// This name stays: five hooks call it to decide whether to queue for replay.
export const isOfflineError = isTransportFailure;

/**
 * Optimistic local cache mutation — used when a write was queued to the
 * outbox so the UI reflects the change immediately without a sync.
 * Desktop-only; web no-ops.
 *
 *   - upsertCachedRow('expenses', newExpense)
 *   - decrementCachedStock([{ id, quantity }])
 */
export async function upsertCachedRow(table, row) {
  if (!localFirstEnabled() || !row || !row.id) return;
  await noteLocalEdit(table);
  try { await putRecords(table, [row]); } catch (_) {}
}

/**
 * Merge server rows into the local cache (local-first installs only), and drop
 * the ones the server says are gone. Used by the hooks that refresh just the
 * records a save or a realtime event touched, so the cache stays the same as
 * the screen without re-reading whole tables. Logged, never thrown: the rows
 * are already on screen and the next full read rewrites the cache anyway.
 */
export async function upsertCachedRows(table, rows = []) {
  if (!localFirstEnabled() || !rows?.length) return;
  noteReadBack(table, rows.filter((r) => r?.id).map((row) => ({ id: row.id, row })));
  try { await putRecords(table, rows.filter((r) => r?.id)); } catch (err) {
    console.warn(`[hookAdapter] cache merge for ${table} failed:`, err?.message || err);
  }
}

export async function removeCachedRows(table, ids = []) {
  if (!localFirstEnabled() || !ids?.length) return;
  noteReadBack(table, ids.map((id) => ({ id, row: null })));
  try {
    for (const id of ids) await removeRecord(table, id);
  } catch (err) {
    console.warn(`[hookAdapter] cache remove for ${table} failed:`, err?.message || err);
  }
}

export async function decrementCachedStock(items = []) {
  if (!localFirstEnabled() || !items.length) return;
  try {
    const cached = await getRecords('products');
    if (!cached.length) return;
    const decBy = new Map();
    for (const it of items) {
      const pid = it.id || it.productId;
      const qty = Number(it.quantity || 0);
      if (!pid || qty <= 0) continue;
      decBy.set(pid, (decBy.get(pid) || 0) + qty);
    }
    if (!decBy.size) return;
    const updated = cached
      .filter(p => decBy.has(p.id))
      .map(p => ({ ...p, stock: Math.max(0, Number(p.stock || 0) - decBy.get(p.id)) }));
    if (!updated.length) return;
    await noteLocalEdit('products');
    await putRecords('products', updated);
  } catch (_) {/* ignore — cache is best-effort */}
}
