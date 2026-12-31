/**
 * One shared copy per (user, shop, list), for the web.
 * ==========================================================================
 *
 * Every data hook used to keep its own copy of the rows and read whole tables
 * on every mount: landing on the Dashboard read products, opening Inventory
 * read products again. This store keeps ONE copy per list for the signed-in
 * user's current shop, so a screen that opens reuses what was already read,
 * and confirms it with the server in the background instead of making the
 * screen wait.
 *
 * THE RULES (the order they are checked in `read`)
 *
 *   1. A forced read (after a save, a realtime event, Refresh, a retry) always
 *      goes to the server and the caller waits for it -- exactly as before.
 *   2. Rows read from the server less than FRESH_MS ago, with NO write sent
 *      from this tab since, are handed back at once: no request at all.
 *   3. Rows older than that, still with no write since, are handed back at
 *      once MARKED AS A SAVED COPY, and re-checked in the background (the
 *      probe for the tables it covers, else a full read).
 *   4. A list never read in this tab, while this tab has sent no write yet,
 *      may come from the device copy (lib/readCache.js) -- again marked as a
 *      saved copy and re-checked in the background.
 *   5. Anything else waits for the server, as before.
 *
 * "Saved copy" is the contract screens use (hooks/useFreshness.js): while a
 * list is a saved copy, money actions against it wait (lib/moneyGate.js); if
 * the re-check fails the reason is shown with a retry, and the copy is never
 * presented as current.
 *
 * NEVER CACHED: tables tiers.js marks online-only (the ledger, payroll,
 * attendance...) are always read from the server, never reused, never saved.
 *
 * ISOLATION: entries live under the current scope (user + shop). Changing the
 * scope drops every entry at once, a read for any other shop is passed
 * straight to the server and stored nowhere, and a read that finishes after
 * the scope changed is never stored.
 *
 * React-free; tests drive it with fakes (tableStore.test.js).
 */
import { tierOf } from './offline/tiers.js';
import { mergeRecords, advanceWatermark, sinceWatermark, WATERMARK_OVERLAP_MS } from './recordMerge.js';
import { probeCovers, decide, tombstoneIds, readChanged } from './syncProbe.js';

export const FRESH_MS = 60_000;
export const DAILY_MS = 24 * 3600_000;
export const RETRY_FIRST_MS = 1200;
export const RETRY_LATER_MS = 4000;
/** How long "Up to date · 2 new" and the row tint stay after a refresh. */
export const CHANGE_SHOWN_MS = 3000;

const errText = (err) => (err?.message || (typeof err === 'string' ? err : '') || 'The server did not answer.');

/**
 * @param {object} deps
 * @param {object|null} [deps.device]        lib/readCache.js instance, or null
 * @param {() => boolean} [deps.deviceOn]    readCacheEnabled()
 * @param {() => number} [deps.epoch]        lib/writeEpoch.js writeEpoch
 * @param {object|null} [deps.probe]         createProbeBatcher(...) instance, or null
 * @param {() => number} [deps.now]
 * @param {(fn, ms) => any} [deps.setTimer]
 */
export function createTableStore({
  device = null, deviceOn = () => !!device, epoch = () => 0, probe = null,
  now = () => Date.now(), setTimer = (fn, ms) => setTimeout(fn, ms),
} = {}) {
  let scope = { userId: null, tenantId: null };
  let rev = 0;                       // bumps on every scope change
  let entries = new Map();           // key -> entry, current scope only
  let restoredAt;                    // undefined = not known this session
  let lastChange = null;             // { key, table, count, at } after a re-check that found changes
  const listeners = new Set();
  let version = 0;

  const notify = () => {
    version += 1;
    for (const fn of listeners) { try { fn(); } catch (err) { console.error('[tableStore] listener failed:', err); } }
  };

  const inScope = (tenantId) => !!(scope.userId && scope.tenantId && tenantId && String(tenantId) === String(scope.tenantId));
  const shareable = (table) => tierOf(table) !== 'online';
  const deviceAllowed = (table) => !!device && deviceOn() && shareable(table) && tierOf(table) !== null;

  const runFetch = async (fetch) => {
    const res = await fetch();
    if (res?.error) throw res.error;
    return { rows: Array.isArray(res?.data) ? res.data : [], complete: res?.complete !== false };
  };

  const ensure = (key, table, tenantId) => {
    let e = entries.get(key);
    if (!e) {
      e = {
        key, table, tenantId: String(tenantId), rows: null, source: null,
        confirmedAt: null, confirmedEpoch: null, watermark: null, lastFull: null, complete: true,
        savedCopy: false, updating: false, error: null,
        fetch: null, delta: null, owners: new Map(), inflight: null, inflightEpoch: null, checking: null,
        seq: 0, appliedSeq: 0, savedAt: null, freshIds: [], freshAt: null,
      };
      entries.set(key, e);
    }
    return e;
  };

  const deliver = (e, rows, except = null) => {
    for (const [owner, fn] of e.owners) {
      if (owner === except) continue;
      try { fn(rows); } catch (err) { console.error(`[tableStore] ${e.key}: a screen could not take the rows:`, err); }
    }
  };

  const saveToDevice = (e, myRev) => {
    if (!deviceAllowed(e.table) || myRev !== rev) return;
    const { userId, tenantId } = scope;
    device.putList(userId, tenantId, e.key, {
      rows: e.rows, watermark: e.watermark, lastFull: e.lastFull, complete: e.complete, savedAt: now(),
    });
  };

  /** A saved copy was confirmed and some rows moved: say so for a moment. */
  const noteChange = (e, ids) => {
    if (!ids.length) return;
    e.freshIds = ids;
    e.freshAt = now();
    lastChange = { key: e.key, table: e.table, count: ids.length, at: e.freshAt };
  };

  /**
   * The server's whole list landed: it is current. A read that started before
   * a newer one already landed is dropped, so an older answer never replaces
   * a newer one.
   */
  const takeFull = (e, { rows, complete }, startEpoch, myRev, mySeq) => {
    if (myRev !== rev || mySeq < e.appliedSeq) return false;
    e.appliedSeq = mySeq;
    if (e.savedCopy && Array.isArray(e.rows)) {
      const had = new Set(e.rows.map((r) => r?.id));
      noteChange(e, rows.filter((r) => r?.id != null && !had.has(r.id)).map((r) => r.id));
    }
    e.rows = rows;
    e.savedAt = now();
    e.complete = complete;
    e.source = 'server';
    e.confirmedAt = now();
    e.confirmedEpoch = startEpoch;
    e.watermark = advanceWatermark(null, rows);
    e.lastFull = now();
    e.savedCopy = false;
    e.error = null;
    saveToDevice(e, myRev);
    return true;
  };

  /**
   * A blocking full read. Same retry as the old web path (one retry after a
   * beat; then a later try that pushes rows to the screens when it lands).
   * On failure with rows already held, keeps them -- marked a saved copy with
   * the reason -- rather than blanking the screen.
   */
  const full = (e, caller) => {
    // Join a read in flight only if no write was sent since it started: a
    // read that began before a save must not answer for after it.
    if (e.inflight && e.inflightEpoch === epoch()) return e.inflight;
    const myRev = rev;
    const startEpoch = epoch();
    const mySeq = ++e.seq;
    e.updating = true;
    notify();
    const attempt = async () => {
      const got = await runFetch(e.fetch);
      if (takeFull(e, got, startEpoch, myRev, mySeq)) deliver(e, got.rows, caller);
      return got.rows;
    };
    e.inflightEpoch = startEpoch;
    const p = (async () => {
      try {
        return await attempt();
      } catch (err) {
        console.warn(`[tableStore] ${e.key} read failed, retrying:`, errText(err));
        await new Promise((r) => setTimer(r, RETRY_FIRST_MS));
        if (myRev !== rev) return [];
        try {
          return await attempt();
        } catch (err2) {
          console.warn(`[tableStore] ${e.key} retry failed:`, errText(err2));
          if (myRev !== rev) return [];
          e.error = errText(err2);
          if (e.rows) e.savedCopy = true;
          // The later try is one attempt: it is already full()'s last.
          setTimer(() => { if (myRev === rev && e.owners.size) background(e, { retries: false }); }, RETRY_LATER_MS);
          return e.rows || [];
        }
      } finally {
        if (myRev === rev && e.inflight === p) { e.updating = !!e.checking; e.inflight = null; notify(); }
      }
    })();
    e.inflight = p;
    return p;
  };

  /**
   * A full read in the background: rows go to the screens when it lands.
   *
   * Same timed retries as full(): one retry after RETRY_FIRST_MS, then one
   * later try after RETRY_LATER_MS while a screen is on the list. Without them
   * a single failed re-check left the list a failed saved copy -- and every
   * money action held on it -- until someone pressed Try again. `retries:
   * false` is that later try itself (and full()'s), so it never loops.
   */
  const background = (e, { retries = true } = {}) => {
    if (e.inflight || e.checking) return e.inflight || e.checking;
    const myRev = rev;
    const startEpoch = epoch();
    const mySeq = ++e.seq;
    e.savedCopy = e.savedCopy || !!e.rows;
    e.updating = true;
    notify();
    e.inflightEpoch = startEpoch;
    const attempt = async () => {
      const got = await runFetch(e.fetch);
      if (takeFull(e, got, startEpoch, myRev, mySeq)) deliver(e, got.rows);
    };
    const p = (async () => {
      try {
        await attempt();
      } catch (err) {
        if (!retries) {
          console.error(`[tableStore] ${e.key}: could not confirm the saved copy:`, err);
          if (myRev === rev) e.error = errText(err);
          return;
        }
        console.warn(`[tableStore] ${e.key}: could not confirm the saved copy, retrying:`, errText(err));
        await new Promise((r) => setTimer(r, RETRY_FIRST_MS));
        if (myRev !== rev) return;
        try {
          await attempt();
        } catch (err2) {
          console.error(`[tableStore] ${e.key}: could not confirm the saved copy:`, err2);
          if (myRev !== rev) return;
          e.error = errText(err2);
          setTimer(() => {
            if (myRev === rev && e.owners.size && !e.inflight && !e.checking) background(e, { retries: false });
          }, RETRY_LATER_MS);
        }
      } finally {
        if (myRev === rev && e.inflight === p) { e.updating = false; e.inflight = null; notify(); }
      }
    })();
    e.inflight = p;
    return p;
  };

  // ── restore ──────────────────────────────────────────────────────────────
  const learnRestore = async (value) => {
    const v = value ?? null;
    const myRev = rev;
    if (restoredAt === undefined && device && deviceOn()) {
      const meta = await device.getMeta(scope.userId, scope.tenantId);
      if (myRev !== rev) return false;
      if (meta && 'restoredAt' in meta) restoredAt = meta.restoredAt;
    }
    const changed = restoredAt !== undefined && restoredAt !== v;
    restoredAt = v;
    if (device && deviceOn()) device.putMeta(scope.userId, scope.tenantId, { restoredAt: v });
    if (!changed) return false;
    // The shop was restored: nothing held can be trusted. Drop the device copy
    // and read every list again.
    console.info('[tableStore] the shop was restored; reloading every list');
    if (device) await device.clearShop(scope.userId, scope.tenantId);
    if (myRev !== rev) return true;
    for (const e of entries.values()) {
      e.watermark = null;
      e.lastFull = null;
      if (e.fetch) { e.inflight = null; e.checking = null; background(e); }
    }
    return true;
  };

  // ── re-check ─────────────────────────────────────────────────────────────
  const canDelta = (e) => !!(probe && e.delta?.client && probeCovers(e.table) && e.watermark
    && e.complete && e.lastFull != null && now() - e.lastFull < DAILY_MS);

  /**
   * Re-check one list with the probe, or a full read when the probe cannot
   * answer for it. A probe error falls back to a full read; the list stays a
   * saved copy until one of them lands.
   */
  const recheck = (e) => {
    if (e.inflight || e.checking) return e.inflight || e.checking;
    if (!canDelta(e)) return background(e);
    const myRev = rev;
    const startEpoch = epoch();
    e.savedCopy = true;
    e.updating = true;
    notify();
    e.checking = (async () => {
      const since = sinceWatermark(e.watermark, WATERMARK_OVERLAP_MS);
      const k = `w.${e.key}`;
      let goFull = false;
      try {
        const ans = await probe.ask(scope.tenantId, { [k]: { t: e.table, s: since } }, e.delta.client);
        if (myRev !== rev) return;
        if (await learnRestore(ans.restored_at)) return;   // every list reloads
        const d = decide(ans.t?.[k], e.table);
        if (d.kind === 'full') { goFull = true; return; }
        const rows = d.kind === 'rows'
          ? await readChanged({ client: e.delta.client, tenantId: scope.tenantId, table: e.table, select: e.delta.select || '*', since })
          : [];
        if (myRev !== rev) return;
        const keep = e.delta.keep || (() => true);
        const removeIds = [...tombstoneIds(e.rows, d.tombstones), ...rows.filter((r) => !keep(r)).map((r) => r.id)];
        const merged = mergeRecords(e.rows || [], rows.filter((r) => keep(r) || r.deleted_at), {
          tenantId: scope.tenantId, removeIds, compare: e.delta.compare,
        });
        e.rows = merged.rows;
        noteChange(e, merged.upserted);
        e.savedAt = now();
        // Next time ask from the server's own clock (less the overlap), as the
        // phone does: the newest rows are not re-read on every return.
        e.watermark = advanceWatermark(advanceWatermark(e.watermark, rows), [{ updated_at: ans.now }]);
        e.confirmedAt = now();
        e.confirmedEpoch = startEpoch;
        e.savedCopy = false;
        e.error = null;
        e.source = 'server';
        saveToDevice(e, myRev);
        if (merged.changed) deliver(e, e.rows);
      } catch (err) {
        console.warn(`[tableStore] ${e.key}: change check failed, reading the list whole:`, errText(err));
        goFull = true;
      } finally {
        if (myRev === rev) {
          e.checking = null;
          e.updating = !!e.inflight;
          notify();
          // A failed or unusable probe never leaves the list marked current.
          if (goFull) background(e);
        }
      }
    })();
    return e.checking;
  };

  // ── the read ─────────────────────────────────────────────────────────────
  /** Whether this store answers for (shop, table) at all. */
  const handles = (tenantId, table) => inScope(tenantId) && shareable(table);

  /**
   * @param {string} key   the list: a table, or table:variant when the query shape differs
   * @param {object} o
   * @param {string} o.table
   * @param {string} o.tenantId
   * @param {() => Promise<{data, error}>} o.fetch   the full read
   * @param {boolean} [o.reuse]   a screen opening (rules 2-4 apply); else forced
   * @param {object} [o.owner]    the screen (a stable object), for rows that land later
   * @param {(rows) => void} [o.onRefresh]
   * @param {{client, select?, keep?, compare?}} [o.delta]  how to patch it from the probe
   * @returns {Promise<any[]>}
   */
  const read = async (key, { table, tenantId, fetch, reuse = false, owner = null, onRefresh = null, delta = null }) => {
    // Another shop, no scope, or an online-only table: straight to the server,
    // stored nowhere. (hookAdapter checks `handles` first and keeps its old
    // path for these; this is the backstop.)
    if (!handles(tenantId, table)) return (await runFetch(fetch)).rows;
    const e = ensure(key, table, tenantId);
    e.fetch = fetch;
    e.delta = delta;
    if (owner && onRefresh) e.owners.set(owner, onRefresh);
    if (!reuse) return full(e, owner);

    const noWriteSince = e.confirmedEpoch != null && e.confirmedEpoch === epoch();
    if (e.rows && e.source === 'server' && noWriteSince) {
      if (!e.savedCopy && now() - e.confirmedAt < FRESH_MS) return e.rows;       // rule 2
      recheck(e);                                                                 // rule 3
      return e.rows;
    }
    if (e.rows && e.source === 'device' && epoch() === 0) return e.rows;         // already being confirmed

    if (!e.rows && epoch() === 0 && deviceAllowed(table)) {                       // rule 4
      const myRev = rev;
      const saved = await device.getList(scope.userId, scope.tenantId, key);
      if (myRev !== rev || !inScope(tenantId)) return (await runFetch(fetch)).rows;
      if (!e.rows && Array.isArray(saved?.rows) && epoch() === 0) {
        e.rows = saved.rows;
        e.source = 'device';
        e.watermark = saved.watermark || null;
        e.lastFull = saved.lastFull ?? null;
        e.complete = saved.complete !== false;
        e.savedAt = saved.savedAt ?? null;
        e.savedCopy = true;
        recheck(e);
        return e.rows;
      }
      if (e.rows && e.source === 'server') return e.rows;   // another screen read it meanwhile
    }
    return full(e, owner);                                                        // rule 5
  };

  /** Back to the tab: re-check these lists (one probe for all that it covers). */
  const refresh = (tenantId, keys) => {
    if (!inScope(tenantId)) return Promise.resolve();
    const jobs = [];
    for (const k of keys) {
      const e = entries.get(k);
      if (!e || !e.fetch || !e.rows) continue;
      jobs.push(recheck(e));
    }
    return Promise.all(jobs).then(() => undefined);
  };

  /** "Try again" on a failed re-check: a full read in the background. */
  const retry = (tenantId, keys) => {
    if (!inScope(tenantId)) return Promise.resolve();
    return Promise.all(keys.map((k) => {
      const e = entries.get(k);
      if (!e?.fetch) return null;
      e.error = null;
      return background(e);
    })).then(() => undefined);
  };

  const summarise = (list) => {
    let savedCopy = false; let updating = false; let error = null; let savedAt = null;
    const freshIds = [];
    for (const e of list) {
      if (e.savedCopy) {
        savedCopy = true;
        if (e.savedAt != null && (savedAt == null || e.savedAt < savedAt)) savedAt = e.savedAt;
      }
      if (e.updating && e.savedCopy) updating = true;
      if (e.error && !error) error = e.error;
      if (e.freshAt != null && now() - e.freshAt < CHANGE_SHOWN_MS) freshIds.push(...e.freshIds);
    }
    return { savedCopy, updating, error, savedAt, freshIds };
  };

  /** What a screen shows about these lists. */
  const freshness = (tenantId, keys) => {
    if (!inScope(tenantId)) return summarise([]);
    return summarise(keys.map((k) => entries.get(k)).filter(Boolean));
  };

  /**
   * When every list a screen is showing was last read from the server: the
   * oldest of them (ms). null when no screen holds a list, or when any list on
   * screen has never been read yet -- unknown is said as nothing, never
   * guessed. A device copy counts from when it was saved, which is right
   * after the read that produced it.
   */
  const onScreenReadAt = () => {
    let at = null;
    let any = false;
    for (const e of entries.values()) {
      if (!e.owners.size) continue;
      any = true;
      if (e.savedAt == null) return null;
      if (at == null || e.savedAt < at) at = e.savedAt;
    }
    return any ? at : null;
  };

  /**
   * The top-bar status, over every list held for this shop:
   *   'updating'  a saved copy is on screen and being confirmed
   *   'stale'     a saved copy is on screen and could not be confirmed
   *   'ok'        everything on screen is the server's
   * `change` is set for CHANGE_SHOWN_MS after a confirm that found new rows.
   * `readAt` is onScreenReadAt(): the web menu's "Last updated".
   */
  const status = () => {
    const sum = summarise([...entries.values()]);
    const state = sum.savedCopy ? (sum.error && !sum.updating ? 'stale' : 'updating') : (sum.error ? 'stale' : 'ok');
    const change = lastChange && now() - lastChange.at < CHANGE_SHOWN_MS ? { ...lastChange } : null;
    return { state, savedAt: sum.savedAt, error: sum.error, change, readAt: onScreenReadAt() };
  };

  /**
   * "Refresh now" in the web top bar: every list a screen is showing, read
   * whole from the server (a forced read, as the Dashboard's old Refresh
   * button did), the caller waiting. Rows go to every screen on the list.
   * A read that fails keeps its rows as a saved copy with the server's reason
   * (full()), and the first reason is handed back so the menu can say it.
   * Resolves to { ok, error, count }.
   */
  const reloadOnScreen = async () => {
    const myRev = rev;
    const list = [...entries.values()].filter((e) => e.fetch && e.owners.size);
    // A new attempt: the old reason goes until this one answers.
    for (const e of list) e.error = null;
    const jobs = list.map((e) => full(e, null));
    await Promise.all(jobs);
    if (myRev !== rev) return { ok: true, error: null, count: 0 };   // shop switched: nothing to report
    const failed = list.find((e) => e.error);
    return { ok: !failed, error: failed ? failed.error : null, count: list.length };
  };

  const releaseOwner = (owner) => {
    for (const e of entries.values()) e.owners.delete(owner);
  };

  /** Sign-in, sign-out, shop switch. Drops every entry at once. */
  const setScope = ({ userId = null, tenantId = null } = {}) => {
    const u = userId ? String(userId) : null;
    const t = tenantId ? String(tenantId) : null;
    if (scope.userId === u && scope.tenantId === t) return;
    scope = { userId: u, tenantId: t };
    rev += 1;
    entries = new Map();
    restoredAt = undefined;
    lastChange = null;
    notify();
  };

  /** Sign-out: memory and every saved copy on this device. */
  const clearAll = async () => {
    setScope({});
    if (device) await device.clearAll();
  };

  return {
    read, handles, refresh, retry, freshness, status, releaseOwner, setScope, clearAll, learnRestore,
    reloadOnScreen, onScreenReadAt,
    /** Whether any screen holds a list right now. */
    hasOnScreen: () => [...entries.values()].some((e) => e.owners.size > 0),
    /** Every list held for this shop that has screens on it: "Try again" in the top bar. */
    retryAll: () => retry(scope.tenantId, [...entries.values()].filter((e) => e.error || e.savedCopy).map((e) => e.key)),
    subscribe(fn) { listeners.add(fn); return () => listeners.delete(fn); },
    get version() { return version; },
    get scope() { return { ...scope }; },
    /** Tests and diagnostics. */
    entry: (key) => entries.get(key) || null,
  };
}
