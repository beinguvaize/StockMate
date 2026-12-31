/**
 * "Refresh now" in the web top bar's one control (approved websync boards,
 * 6 Dec 2026). It replaces the round top-bar refresh button (which ran the
 * desktop sync step and re-read nothing on screen) and the Dashboard's own
 * Refresh button.
 *
 *   run()            re-reads every list a screen on the page is showing,
 *                    through the shared read store (tableStore
 *                    reloadOnScreen), and every page read outside it (below).
 *                    Resolves to { ok, error }: `error` is the server's reason
 *                    when anything failed, never a bare count.
 *   addReader(r)     a read the shared store does not hold (the ledger, the
 *                    Day Book, reports, the Dashboard's balances, KPIs and
 *                    P&L...) while its screen is mounted; hooks use
 *                    hooks/usePageRead. Returns the removal.
 *   readAt()         the menu's "Last updated": the oldest successful read of
 *                    everything on the page, store lists and readers alike, or
 *                    null when any of them is not known.
 *   onRefreshNow(fn) a plain listener; fn may return a promise, and a
 *                    rejection counts as a failure with its reason.
 *
 * A READER is { refetch, loading, error, readAt }, kept up to date by its
 * hook (report). Its readAt is set only when a read is SEEN to succeed:
 * loading going from true to false with no error, an error clearing, or a
 * Refresh now of it finishing with no error. A reader never seen to succeed
 * has readAt null, and so does the page's "Last updated": unknown is shown as
 * nothing, never guessed.
 *
 * The store's reads start before any reader or listener runs, so a hook that
 * forces a read of the same list joins the one in flight (tableStore full()).
 *
 * React-free; refreshNow.test.js drives it with a fake store and clock.
 */
import { readStore } from './readStore.js';

/** How long Refresh now waits for one read before saying it did not answer. */
export const READER_WAIT_MS = 20_000;
/**
 * After a re-read resolves, how long to wait for its hook to report the new
 * state (React commits and runs effects after the promise). A read whose
 * state did not change (still fine, or still the same error) reports
 * nothing, so after this the state already held is the answer.
 */
export const REPORT_GRACE_MS = 300;

const reason = (err) => (err?.message || (typeof err === 'string' ? err : '') || 'The server did not answer.');

export function createRefreshNow({
  store, now = () => Date.now(), setTimer = (fn, ms) => setTimeout(fn, ms), clearTimer = (t) => clearTimeout(t),
} = {}) {
  const pages = new Set();
  const readers = new Set();
  const listeners = new Set();
  let version = 0;
  const notify = () => {
    version += 1;
    for (const fn of listeners) { try { fn(); } catch (err) { console.error('[refreshNow] listener failed:', err); } }
  };

  /** A reader for one hook. `report` is called on every change of its state. */
  const createReader = () => {
    const r = {
      refetch: null, loading: false, error: null, readAt: null, reports: 0, waiters: [],
      report({ refetch, loading = false, error = null }) {
        r.reports += 1;
        const wasLoading = r.loading;
        const hadError = r.error;
        r.refetch = refetch;
        r.loading = !!loading;
        r.error = error || null;
        if (!r.loading && !r.error && (wasLoading || hadError)) { r.readAt = now(); notify(); }
        for (const fn of [...r.waiters]) fn();
      },
    };
    return r;
  };

  const addReader = (r) => {
    readers.add(r);
    notify();
    return () => { if (readers.delete(r)) notify(); };
  };

  /** Resolves true once pred() holds (checked on every report), false after ms. */
  const waitUntil = (r, pred, ms) => new Promise((res) => {
    if (pred()) { res(true); return; }
    let t = null;
    const check = () => {
      if (!pred()) return;
      r.waiters = r.waiters.filter((w) => w !== check);
      clearTimer(t);
      res(true);
    };
    r.waiters.push(check);
    t = setTimer(() => { r.waiters = r.waiters.filter((w) => w !== check); res(false); }, ms);
  });

  /** Re-read one reader and wait for it to settle; throws with its reason. */
  const runReader = async (r) => {
    if (!r.refetch) return;
    const before = r.reports;
    await r.refetch();
    // The hook's own report of the answer, if its state changed.
    await waitUntil(r, () => r.reports > before && !r.loading, REPORT_GRACE_MS);
    if (r.loading && !(await waitUntil(r, () => !r.loading, READER_WAIT_MS))) {
      throw new Error('The server did not answer in time.');
    }
    if (r.error) throw (typeof r.error === 'string' ? new Error(r.error) : r.error);
    r.readAt = now();
    notify();
  };

  const readAt = () => {
    let at = store.onScreenReadAt ? store.onScreenReadAt() : null;
    if (at == null && store.hasOnScreen && store.hasOnScreen()) return null;   // a list on screen, never read
    for (const r of readers) {
      if (r.readAt == null) return null;
      if (at == null || r.readAt < at) at = r.readAt;
    }
    return at;
  };

  return {
    createReader,
    addReader,
    readAt,
    onRefreshNow(fn) {
      pages.add(fn);
      return () => { pages.delete(fn); };
    },
    async run() {
      const jobs = [
        Promise.resolve(store.reloadOnScreen()).then((res) => {
          if (res && res.ok === false) throw new Error(res.error || 'The server did not answer.');
        }),
      ];
      for (const r of [...readers]) jobs.push(Promise.resolve().then(() => runReader(r)));
      for (const fn of [...pages]) jobs.push(Promise.resolve().then(() => fn()));
      const settled = await Promise.allSettled(jobs);
      notify();
      const failed = settled.find((s) => s.status === 'rejected');
      if (failed) {
        console.error('[refreshNow] could not get the latest:', failed.reason);
        return { ok: false, error: reason(failed.reason) };
      }
      return { ok: true, error: null };
    },
    subscribe(fn) { listeners.add(fn); return () => listeners.delete(fn); },
    get version() { return version; },
  };
}

export const pageReads = createRefreshNow({ store: readStore });

/** The web top bar's "Refresh now" / "Try again". */
export const refreshNow = () => pageReads.run();

/** A page with figures outside the shared store re-reads them on Refresh now. */
export const onRefreshNow = (fn) => pageReads.onRefreshNow(fn);
