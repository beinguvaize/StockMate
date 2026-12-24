/**
 * Picking up a new build without pulling the page out from under a bill.
 *
 * How it worked before: a returning visitor is served the old build from the
 * service worker's precache. The new worker installs in the background and,
 * with skipWaiting + clientsClaim, takes the page over a few seconds later --
 * but the JavaScript running is still the old build, and main.jsx only
 * reloaded once the tab went into the BACKGROUND. So the whole first session
 * after a deploy ran the previous version.
 *
 * Now, when the new worker takes over (`controllerchange`):
 *
 *   1. Within QUIET_BOOT_MS of the page starting, before the user has typed,
 *      tapped or clicked anything, and with nothing busy: reload at once. This
 *      is the common case -- the update lands while the page is still opening.
 *   2. Otherwise wait, and reload at the next screen change (route change),
 *      unless something is busy then; in that case keep waiting.
 *   3. As before, reload when the tab goes into the background.
 *
 * "Busy" means a reload would lose or interrupt something: unsaved work a
 * screen has declared (the POS cart with items, the open checkout --
 * lib/unsavedWork.js), an open dialog, typing in a form since the last screen
 * change, or a write in flight (a save, or the offline outbox syncing).
 * NEVER during a save: even the background reload waits for a write to finish.
 *
 * Waiting for a screen change is not enough on a screen that stays put (New
 * invoice keeps the printed bill on screen after "Invoice only" is saved; a
 * till can sit on one screen all day). So once a new build has taken over,
 * `stale` turns on and the page shows a small "A new version is ready" notice
 * with a Reload button (components/UpdateNotice.jsx). Pressing it goes through
 * requestReload(): refused while a save or a sync is running ('saving'),
 * asks first when there is unsaved work ('unsaved'), else reloads. The notice
 * can be closed; it comes back at the next screen change while still stale.
 *
 * Finding the new build at all: the browser only looks for a new service
 * worker on a full page load. A single-page app never does one, so a tab left
 * open for hours never learned a deploy had happened. Now the page asks
 * (registration.update()) every UPDATE_CHECK_MS, and when the tab comes back
 * into view or back online -- never more often than MIN_CHECK_GAP_MS, never
 * offline, and no more once a new build is known.
 *
 * The desktop app is left alone: it has no
 * service worker (vite.config.js leaves the PWA plugin out of Electron builds
 * and file:// cannot register one) and updates through electron-updater; the
 * Electron check below is a second lock, not the mechanism.
 */

export const QUIET_BOOT_MS = 10_000;
export const SAVE_RETRY_MS = 1_000;
export const UPDATE_CHECK_MS = 30 * 60_000;
export const MIN_CHECK_GAP_MS = 5 * 60_000;

const TOUCH_EVENTS = ['pointerdown', 'keydown', 'touchstart'];

/**
 * @param {object} deps
 * @param {{ controller: any, addEventListener: Function }} deps.container  navigator.serviceWorker
 * @param {() => boolean} deps.isBusy     unsaved work, dialog open, write in flight
 * @param {() => boolean} deps.isSaving   a write in flight
 */
export function createSwUpdater({
  container,
  win = typeof window !== 'undefined' ? window : null,
  doc = typeof document !== 'undefined' ? document : null,
  now = () => Date.now(),
  reload = () => window.location.reload(),
  isElectron = () => false,
  isBusy = () => false,
  isSaving = () => false,
  bootAt = now(),
  setTimer = (fn, ms) => setTimeout(fn, ms),
  setEvery = (fn, ms) => setInterval(fn, ms),
  clearEvery = (id) => clearInterval(id),
  isOnline = () => (typeof navigator === 'undefined' ? true : navigator.onLine !== false),
} = {}) {
  let touched = false;
  let typedInForm = false;
  let pending = false;
  let reloading = false;
  let hadController = false;
  let started = false;
  let stale = false;
  let dismissed = false;
  let lastCheck = -Infinity;
  let everyId = null;
  let state = { stale: false, dismissed: false };
  const listeners = new Set();
  const emit = () => {
    state = { stale, dismissed };
    for (const fn of [...listeners]) { try { fn(state); } catch { /* a listener's fault is not ours */ } }
  };

  const busy = () => typedInForm || !!isBusy();

  const doReload = () => {
    if (reloading) return;
    // Never during a save: try again shortly. Whatever made us decide to
    // reload still holds afterwards (the tab is still hidden, or the screen
    // change has happened).
    if (isSaving()) { setTimer(() => { if (doc?.hidden || !busy()) doReload(); }, SAVE_RETRY_MS); return; }
    reloading = true;
    reload();
  };

  const onTouch = () => { touched = true; };
  const onInput = (e) => {
    touched = true;
    const t = e?.target;
    if (t?.closest?.('form, [role="dialog"], [aria-modal="true"], dialog')) typedInForm = true;
  };
  const onVisibility = () => { if (pending && doc?.hidden) doReload(); };

  const onControllerChange = () => {
    // Null on a first visit: the worker installing for the first time, with
    // nothing stale to replace. From then on the page IS controlled, so the
    // next deploy counts (before, a tab opened on a first visit never picked
    // up any later build).
    if (!hadController) { hadController = true; return; }
    if (pending || reloading) return;
    // This page now runs an older build than the one in charge. Whatever
    // happens next (an immediate reload may still be refused by a save), the
    // notice and the later chances stand.
    pending = true;
    stale = true;
    doc?.addEventListener('visibilitychange', onVisibility);
    if (doc?.hidden) { doReload(); return; }
    if (!touched && now() - bootAt <= QUIET_BOOT_MS && !busy() && !isSaving()) { doReload(); return; }
    emit();
  };

  /** Ask the server for a newer build. Cheap (one small request), throttled. */
  const checkForUpdate = async () => {
    if (!started || stale || reloading || !isOnline()) return false;
    if (now() - lastCheck < MIN_CHECK_GAP_MS) return false;
    lastCheck = now();
    try {
      const reg = await container.getRegistration?.();
      await reg?.update?.();
      return true;
    } catch {
      // Offline after all, or the server blinked: the next check tries again.
      return false;
    }
  };
  const onBackInView = () => { if (!doc?.hidden) checkForUpdate(); };
  const onOnline = () => { checkForUpdate(); };

  return {
    start() {
      if (started || !container || isElectron()) return false;
      started = true;
      hadController = !!container.controller;
      container.addEventListener('controllerchange', onControllerChange);
      for (const e of TOUCH_EVENTS) win?.addEventListener(e, onTouch, { capture: true, passive: true });
      win?.addEventListener('input', onInput, { capture: true, passive: true });
      doc?.addEventListener('visibilitychange', onBackInView);
      win?.addEventListener('online', onOnline);
      everyId = setEvery(() => { checkForUpdate(); }, UPDATE_CHECK_MS);
      return true;
    },
    /** Undo start(): every listener and the timer. */
    stop() {
      if (!started) return;
      started = false;
      container.removeEventListener?.('controllerchange', onControllerChange);
      for (const e of TOUCH_EVENTS) win?.removeEventListener(e, onTouch, { capture: true });
      win?.removeEventListener('input', onInput, { capture: true });
      doc?.removeEventListener('visibilitychange', onBackInView);
      doc?.removeEventListener('visibilitychange', onVisibility);
      win?.removeEventListener('online', onOnline);
      if (everyId != null) clearEvery(everyId);
      everyId = null;
      listeners.clear();
    },
    checkForUpdate,
    /**
     * The Reload button. 'saving': a save or sync is running, nothing done.
     * 'unsaved': there is work a reload would lose; call again with
     * { confirmed: true } once the user has said so. 'reloading': gone.
     */
    requestReload({ confirmed = false } = {}) {
      if (reloading) return 'reloading';
      if (isSaving()) return 'saving';
      if (!confirmed && busy()) return 'unsaved';
      reloading = true;
      reload();
      return 'reloading';
    },
    /** Close the notice until the next screen change. */
    dismiss() { if (!dismissed) { dismissed = true; emit(); } },
    subscribe(fn) { listeners.add(fn); return () => listeners.delete(fn); },
    getState() { return state; },
    /** Call on every screen change (App.jsx). */
    routeChanged() {
      if (pending && !busy()) doReload();
      // A form on the screen just left is gone; only the new screen counts.
      typedInForm = false;
      // Closed notice: back on the new screen while still out of date.
      if (dismissed && !reloading) { dismissed = false; emit(); }
    },
    get pending() { return pending; },
  };
}
