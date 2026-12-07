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
 * Nothing is shown to the user. The desktop app is left alone: it has no
 * service worker (vite.config.js leaves the PWA plugin out of Electron builds
 * and file:// cannot register one) and updates through electron-updater; the
 * Electron check below is a second lock, not the mechanism.
 */

export const QUIET_BOOT_MS = 10_000;
export const SAVE_RETRY_MS = 1_000;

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
} = {}) {
  let touched = false;
  let typedInForm = false;
  let pending = false;
  let reloading = false;
  let hadController = false;
  let started = false;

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
    // nothing stale to replace.
    if (!hadController || pending || reloading) return;
    if (doc?.hidden) { doReload(); return; }
    if (!touched && now() - bootAt <= QUIET_BOOT_MS && !busy() && !isSaving()) { doReload(); return; }
    pending = true;
    doc?.addEventListener('visibilitychange', onVisibility);
  };

  return {
    start() {
      if (started || !container || isElectron()) return false;
      started = true;
      hadController = !!container.controller;
      container.addEventListener('controllerchange', onControllerChange);
      for (const e of TOUCH_EVENTS) win?.addEventListener(e, onTouch, { capture: true, passive: true });
      win?.addEventListener('input', onInput, { capture: true, passive: true });
      return true;
    },
    /** Call on every screen change (App.jsx). */
    routeChanged() {
      if (pending && !busy()) doReload();
      // A form on the screen just left is gone; only the new screen counts.
      typedInForm = false;
    },
    get pending() { return pending; },
  };
}
