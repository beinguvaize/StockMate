/**
 * "Refresh now" in the web top bar's one control (approved websync boards,
 * 6 Dec 2026). It replaces the round top-bar refresh button (which ran the
 * desktop sync step and re-read nothing on screen) and the Dashboard's own
 * Refresh button.
 *
 *   run()            re-reads every list a screen on the page is showing,
 *                    through the shared read store (tableStore
 *                    reloadOnScreen), and tells pages that hold figures of
 *                    their own (the Dashboard's server balances, KPIs, P&L) to
 *                    read them again. Resolves to { ok, error }: `error` is the
 *                    server's reason when anything failed, never a bare count.
 *   onRefreshNow(fn) a page listens; fn may return a promise, and a rejection
 *                    counts as a failure with its reason. Returns the unsubscribe.
 *
 * The store's reads start before any page listener runs, so a page that
 * forces a read of the same list joins the one in flight instead of reading
 * it twice (tableStore full()).
 *
 * React-free; refreshNow.test.js drives it with a fake store.
 */
import { readStore } from './readStore.js';

const reason = (err) => (err?.message || (typeof err === 'string' ? err : '') || 'The server did not answer.');

export function createRefreshNow({ store }) {
  const pages = new Set();
  return {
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
      for (const fn of [...pages]) jobs.push(Promise.resolve().then(() => fn()));
      const settled = await Promise.allSettled(jobs);
      const failed = settled.find((s) => s.status === 'rejected');
      if (failed) {
        console.error('[refreshNow] could not get the latest:', failed.reason);
        return { ok: false, error: reason(failed.reason) };
      }
      return { ok: true, error: null };
    },
  };
}

const shared = createRefreshNow({ store: readStore });

/** The web top bar's "Refresh now" / "Try again". */
export const refreshNow = () => shared.run();

/** A page with figures outside the shared store re-reads them on Refresh now. */
export const onRefreshNow = (fn) => shared.onRefreshNow(fn);
