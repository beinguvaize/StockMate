import { useCallback, useEffect, useMemo, useRef, useState, useSyncExternalStore } from 'react';
import { supabase } from '../lib/supabase';
import { fetchAllPages } from '../lib/fetchAllPages';
import { normalizeNumericRows } from '../lib/numeric';
import { windowOrFilter, windowsKey, windowsFromKey } from '../lib/dashboardWindow';
import { readLane } from '../lib/readLane';
import { listKey, listRead, onListRead } from '../lib/listAnswers';
import { readSavedFigure, saveFigure } from '../lib/dashboardSaved';
import { localFirstEnabled } from '../lib/offline/mode';
import { isElectron } from '../lib/offline/hookAdapter';
import { todayISOInAppTZ } from '../lib/utils';
import { isServerUnreachable, messageOf } from '../lib/serverReach';
import { usePageRead } from './usePageRead';

/**
 * The web Dashboard's narrow reads (web only: the desktop app keeps its
 * cached, offline-capable hooks). Each hook takes a tenant id; null reads
 * nothing, which is how the Dashboard turns one off (desktop) or holds it back
 * until the figures at the top have arrived (below-the-fold lists).
 *
 * None of them works out money. The windowed rows are summed by the page with
 * the rules it always used; the balances come from the server.
 */

// The server's own words; without an answer from it, a plain sentence instead
// of the browser's ("TypeError: Failed to fetch", in Safari "Load failed", with
// a stack trace) or of a gateway in front of the server (a "502 Bad Gateway"
// page, "error code: 521", an empty answer). The console line keeps the error itself.
const reasonOf = (err) => {
  if (!err) return 'Read failed';
  const words = messageOf(err);
  // The server itself always sends words or a code.
  if (isServerUnreachable(err) || /load failed/i.test(words) || (!words && !err.code)) {
    return globalThis.navigator?.onLine === false ? 'no internet connection' : 'the server did not answer';
  }
  const parts = [words || `the server gave no reason (${err.code})`];
  if (err.details) parts.push(err.details);
  if (err.hint) parts.push(err.hint);
  return parts.filter(Boolean).join(' · ');
};

/**
 * Rows of `table` whose date can fall in `windows` (lib/dashboardWindow), not
 * deleted, every page. `rows` is null until the read for THESE windows has
 * answered (never the previous period's rows under the new period's label).
 */
export function useWindowRows(tenantId, table, windows, { columns, order = 'date', numeric = [] } = {}) {
  const key = windowsKey(windows);
  const [state, setState] = useState({ rows: null, error: null, forKey: null });
  const seq = useRef(0);
  const numericKey = numeric.join(',');

  const load = useCallback(async () => {
    if (!tenantId) { setState({ rows: null, error: null, forKey: null }); return; }
    const mine = ++seq.current;
    const w = windowsFromKey(key);
    const res = await fetchAllPages(() => {
      let q = supabase.from(table).select(columns).is('deleted_at', null).eq('tenant_id', tenantId);
      if (w) q = q.or(windowOrFilter(w));
      return q.order(order, { ascending: false }).order('id');
    }, { label: `${table} (dashboard window)` }).catch((error) => ({ data: [], error }));
    if (mine !== seq.current) return;   // a newer period was asked for
    if (res.error) {
      console.error(`[dashboard] ${table} window read failed:`, reasonOf(res.error), res.error);
      setState({ rows: null, error: reasonOf(res.error), forKey: key });
    } else {
      setState({ rows: normalizeNumericRows(res.data, numericKey ? numericKey.split(',') : []), error: null, forKey: key });
    }
  }, [tenantId, table, columns, order, numericKey, key]);

  useEffect(() => { load(); }, [load]);

  const current = state.forKey === key;
  // Refresh now in the web top bar, and its "Last updated" (lib/refreshNow).
  usePageRead(load, { loading: !!tenantId && !current, error: current ? state.error : null, enabled: !!tenantId });
  return {
    rows: current ? state.rows : null,
    error: current ? state.error : null,
    loading: !!tenantId && !current,
    refetch: load,
  };
}

/** The newest `limit` expenses, for "Recent transactions". */
export function useRecentRows(tenantId, table, { columns, limit = 10, numeric = [] } = {}) {
  const [state, setState] = useState({ rows: null, error: null });
  const seq = useRef(0);
  const numericKey = numeric.join(',');
  const load = useCallback(async () => {
    if (!tenantId) { setState({ rows: null, error: null }); return; }
    const mine = ++seq.current;
    const res = await Promise.resolve(supabase.from(table).select(columns).is('deleted_at', null)
      .eq('tenant_id', tenantId).order('date', { ascending: false }).limit(limit))
      .catch((error) => ({ data: null, error }));
    if (mine !== seq.current) return;
    if (res.error) {
      console.error(`[dashboard] recent ${table} read failed:`, reasonOf(res.error), res.error);
      setState({ rows: null, error: reasonOf(res.error) });
    } else {
      setState({ rows: normalizeNumericRows(res.data || [], numericKey ? numericKey.split(',') : []), error: null });
    }
  }, [tenantId, table, columns, limit, numericKey]);
  useEffect(() => { load(); }, [load]);
  // Refresh now in the web top bar, and its "Last updated" (lib/refreshNow).
  usePageRead(load, { loading: !!tenantId && !state.rows && !state.error, error: state.error, enabled: !!tenantId });
  return { ...state, loading: !!tenantId && !state.rows && !state.error, refetch: load };
}

/**
 * Cash balance and You owe, from the server (get_account_balances,
 * get_supplier_owed; migration 20270103_dashboard_balance_reads).
 *
 *   cash   { value, source } | null      owed  { total, count, owing } | null
 *
 * null while reading (the tile shows its placeholder), and null with the
 * server's reason in cashError / owedError when a read fails: a failed read
 * never shows 0, and never the previous answer as if it were current.
 */
export function useDashboardBalances(tenantId, today) {
  const [state, setState] = useState({ cash: null, cashError: null, owed: null, owedAt: null, owedError: null, settled: false });
  const seq = useRef(0);

  const load = useCallback(async () => {
    if (!tenantId) { setState({ cash: null, cashError: null, owed: null, owedAt: null, owedError: null, settled: false }); return; }
    const mine = ++seq.current;
    setState((s) => ({ ...s, cash: null, owed: null, settled: false }));
    const call = (fn, args) => Promise.resolve(supabase.rpc(fn, args)).catch((error) => ({ data: null, error }));
    const [c, o] = await Promise.all([
      call('get_account_balances', { p_tenant_id: tenantId, p_today: today }),
      call('get_supplier_owed', { p_tenant_id: tenantId }),
    ]);
    if (mine !== seq.current) return;
    const next = { cash: null, cashError: null, owed: null, owedAt: null, owedError: null, settled: true };
    if (c.error || !c.data) {
      next.cashError = c.error ? reasonOf(c.error) : 'The server returned no balance';
      console.error('[dashboard] get_account_balances failed:', next.cashError, c.error);
    } else {
      next.cash = { value: Number(c.data.cash_balance) || 0, source: c.data.source || null };
    }
    if (o.error || !o.data) {
      next.owedError = o.error ? reasonOf(o.error) : 'The server returned no figure';
      console.error('[dashboard] get_supplier_owed failed:', next.owedError, o.error);
    } else {
      next.owedAt = Date.now();
      next.owed = {
        total: Number(o.data.total) || 0,
        count: Number(o.data.count) || 0,
        owing: (o.data.owing || []).map((s) => ({ id: s.id, name: s.name, owed: Number(s.owed) || 0 })),
      };
    }
    setState(next);
  }, [tenantId, today]);

  useEffect(() => { load(); }, [load]);
  // Refresh now in the web top bar, and its "Last updated" (lib/refreshNow).
  usePageRead(load, { loading: !!tenantId && !state.settled, error: state.cashError || state.owedError, enabled: !!tenantId });
  return { ...state, refetch: load };
}

/**
 * true once `ready` (the figures at the top have answered) or after
 * `maxWaitMs`, whichever is first; then stays true. Reads behind it start
 * after the page's first figures instead of queueing in front of them.
 */
export function useAfterFirstFigures(ready, maxWaitMs = 8000) {
  const [go, setGo] = useState(false);
  useEffect(() => {
    if (go) return undefined;
    if (ready) { setGo(true); return undefined; }
    const t = setTimeout(() => setGo(true), maxWaitMs);
    return () => clearTimeout(t);
  }, [ready, go, maxWaitMs]);
  return go;
}

/**
 * Whole-list reads wait for the figures at the top (lib/readLane). Call the
 * first one BEFORE the page's data hooks, so the hold is on when they ask, and
 * the second with `ready` once the figures have answered or failed.
 */
export function useHoldListReads() {
  useEffect(() => {
    readLane.arrive();
    return () => readLane.leave();
  }, []);
}
export function useReleaseListReads(ready) {
  useEffect(() => { if (ready) readLane.release(); }, [ready]);
}

const subscribeLane = (fn) => readLane.subscribe(fn);
const laneBusy = () => readLane.busy;
/** true while lists on this page are still being read again from the server. */
export const useListsUpdating = () => useSyncExternalStore(subscribeLane, laneBusy, laneBusy);

/** Today's business date, and a re-render when it changes (page left open past midnight). */
export function useBusinessToday() {
  const [, setDay] = useState(todayISOInAppTZ);
  useEffect(() => {
    const check = () => setDay(todayISOInAppTZ());     // same day: no re-render
    const t = setInterval(check, 20_000);
    const vis = () => { if (document.visibilityState !== 'hidden') check(); };
    if (typeof document !== 'undefined') document.addEventListener?.('visibilitychange', vis);
    return () => { clearInterval(t); if (typeof document !== 'undefined') document.removeEventListener?.('visibilitychange', vis); };
  }, []);
  return todayISOInAppTZ();
}

/** How long after the server's answer the rows may take to reach the screen. */
export const LANDING_MS = 10_000;
/** How soon after the page opens, or the internet returns, a list is asked for. */
export const ASK_MS = 5_000;

/**
 * Has the server answered for this whole list since the page opened?
 *
 *   'waiting'   not yet, and a read is out (or about to be): empty means nothing
 *   'answered'  yes, and the rows on screen are that answer: empty is empty
 *   'failed'    offline, the read failed, or nothing is being read: what is on
 *               screen is the device's copy, and "Try again" asks
 *
 * A local-first shop's hooks hand out the device's copy at once and re-read
 * behind it. What counts is the server's own answer (lib/listAnswers): the
 * whole read succeeded, and every row it gave is on screen. So the device's
 * empty copy, which a retry puts back first, is never taken for "none" unless
 * the server said none. A shop that is not local-first has `loading` and
 * `freshness` to go by. The desktop app is always 'answered': it works from its
 * own copy, as before. (`desktop: true` asks there too: useDeskOwedKnown.)
 */
export function useListAnswer(table, tenantId, rows, { loading = false, freshness = null, online = true, desktop = false } = {}) {
  const key = listKey(table, tenantId);
  const read = useSyncExternalStore(onListRead, () => listRead(key), () => listRead(key));
  const [atOpen] = useState(read);            // an earlier visit's answer says nothing now
  const ids = read === atOpen ? null : read.ids;
  const shown = useMemo(() => {
    if (!ids) return false;
    if (!ids.size) return true;
    const here = new Set((rows || []).map((r) => r?.id));
    return [...ids].every((id) => here.has(id));
  }, [ids, rows]);
  // Once answered it stays so, whatever a later refresh puts up, unless the
  // server gave rows and the screen has none.
  const [done, setDone] = useState(null);     // { key, none: the server said there are none }
  const none = shown && !ids.size;
  useEffect(() => { if (shown) setDone({ key, none }); }, [shown, key, none]);
  const answered = shown || (done?.key === key && (!!rows?.length || (done.none && !ids?.size)));

  // Read, but its rows never reached the screen.
  const landing = read !== atOpen && !read.out && read.ok && !answered;
  const [late, setLate] = useState(null);     // the read that never landed
  const busy = useSyncExternalStore(subscribeLane, laneBusy, laneBusy);
  useEffect(() => {
    if (!landing || busy) return undefined;
    const t = setTimeout(() => setLate(read), LANDING_MS);
    return () => clearTimeout(t);
  }, [landing, busy, read]);

  // Nothing asked for it in the time a page needs to ask: do not claim to be loading.
  const askKey = online && !loading ? key : null;
  const [unasked, setUnasked] = useState(null);
  useEffect(() => {
    setUnasked(null);
    if (!askKey) return undefined;
    const t = setTimeout(() => setUnasked(askKey), ASK_MS);
    return () => clearTimeout(t);
  }, [askKey]);

  if (isElectron() && !desktop) return 'answered';
  if (!localFirstEnabled()) {
    if (freshness?.error) return 'failed';
    return loading || freshness?.savedCopy ? 'waiting' : 'answered';
  }
  if (answered) return 'answered';
  if (!online) return 'failed';
  if (read.out) return 'waiting';
  if (read !== atOpen) return landing && late !== read ? 'waiting' : 'failed';
  return unasked === key ? 'failed' : 'waiting';
}

/**
 * A server figure with its saved copy: `fresh`, which the server gave at `at`
 * (ms), is saved with that time; until it arrives `saved` is { value, at } from
 * this device, or null. Never once the read has `failed`: the page then says so.
 */
export function useSavedFigure(userId, tenantId, part, key, fresh, at, failed = false) {
  useEffect(() => { if (fresh) saveFigure(userId, tenantId, part, key, fresh, at); }, [userId, tenantId, part, key, fresh, at]);
  // Read again when `fresh` goes (a refresh): the answer it just had is saved by then.
  const saved = useMemo(() => (fresh ? null : readSavedFigure(userId, tenantId, part, key)), [userId, tenantId, part, key, fresh]);
  return failed ? null : saved;
}
