/**
 * A lazy file that is missing usually means a deploy happened: the page is an
 * old build, and a reload brings the new one. When the file is missing for
 * good a reload does not help, so it is tried at most once in 30 seconds; after
 * that ErrorBoundary shows its page. Used by main.jsx (vite:preloadError) and
 * ErrorBoundary, which both see the same missing file.
 */
export const RELOAD_KEY = 'chunk_reload_at';
export const RELOAD_EVERY = 30_000;

let reloading = false;

/** Reloads, unless this tab did so in the last 30 seconds. @returns {boolean} the page is reloading */
export function reloadForMissingFile({ storage, reload = () => window.location.reload(), now = Date.now() } = {}) {
  if (reloading) return true; // main.jsx asked a moment ago, for the same file
  try {
    const s = storage || window.sessionStorage;
    if (now - Number(s.getItem(RELOAD_KEY) || 0) <= RELOAD_EVERY) return false;
    s.setItem(RELOAD_KEY, String(now));
  } catch {
    return false; // storage blocked: a loop could not be stopped, so no reload
  }
  reloading = true;
  reload();
  return true;
}

/** Tests only: a new page. */
export const __newPageForTests = () => { reloading = false; };
