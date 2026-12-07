/**
 * When to ask the server "are you there?" -- and, mostly, when not to.
 *
 * The online badge used to probe /auth/v1/health every 25 s, forever, in every
 * tab, visible or not. Each probe carried an `apikey` header, so it was really
 * two requests (an OPTIONS preflight, then the GET): one idle tab made about
 * 4,000 requests a day, all of them telling us nothing new.
 *
 * Now a check happens when something could have changed:
 *   - on start, and when the tab becomes visible again;
 *   - on the browser's own `online` / `offline` events;
 *   - when a request fails at the transport level (CONNECTIVITY_CHECK_EVENT);
 *   - while the badge says OFFLINE, every 30 s, so recovery shows quickly;
 *   - while online, visible AND someone is using the app, every 5 min;
 *   - never while the tab is hidden, and never while nobody has touched the
 *     app for 5 min (the next touch or focus checks again).
 *
 * The rule for showing "offline" is unchanged: two failures in a row. The
 * second one is now taken 5 s after the first instead of a whole interval
 * later, so a real outage shows about as fast as before.
 *
 * Saves do not depend on this badge: the write paths decide offline vs
 * unconfirmed from the request's own outcome (lib/writeOutcome.js).
 */

export const OFFLINE_RETRY_MS = 30_000;
export const ONLINE_ACTIVE_MS = 5 * 60_000;
export const IDLE_AFTER_MS = 5 * 60_000;
export const CONFIRM_FAIL_MS = 5_000;
export const FAILS_TO_SHOW_OFFLINE = 2;

const ACTIVITY_EVENTS = ['pointerdown', 'keydown', 'touchstart'];

/**
 * @param {object} deps
 * @param {() => Promise<boolean>} deps.probe
 * @param {(online: boolean) => void} deps.onChange   called on every result
 * @param {string} [deps.checkEvent]  window event that asks for a check now
 */
export function createConnectivityMonitor({
  probe,
  onChange,
  checkEvent,
  win = typeof window !== 'undefined' ? window : null,
  doc = typeof document !== 'undefined' ? document : null,
  now = () => Date.now(),
  setTimer = (fn, ms) => setTimeout(fn, ms),
  clearTimer = (t) => clearTimeout(t),
} = {}) {
  let fails = 0;
  let online = true;
  let inflight = null;
  let timer = null;
  let stopped = false;
  let lastActivity = now();

  const hidden = () => doc?.visibilityState === 'hidden';
  const idle = () => now() - lastActivity >= IDLE_AFTER_MS;

  const cancel = () => { if (timer != null) { clearTimer(timer); timer = null; } };

  const schedule = () => {
    cancel();
    if (stopped || hidden()) return;
    let ms;
    if (fails > 0 && fails < FAILS_TO_SHOW_OFFLINE) ms = CONFIRM_FAIL_MS;
    else if (!online) ms = OFFLINE_RETRY_MS;
    else if (idle()) return;           // resumes on the next touch / focus
    else ms = ONLINE_ACTIVE_MS;
    timer = setTimer(() => { timer = null; check(); }, ms);
  };

  const check = () => {
    if (stopped) return Promise.resolve(online);
    if (inflight) return inflight;
    cancel();
    inflight = (async () => {
      let reachable = false;
      try { reachable = !!(await probe()); } catch (_) { reachable = false; }
      if (stopped) return online;
      if (reachable) {
        fails = 0;
        online = true;
      } else {
        fails += 1;
        if (fails >= FAILS_TO_SHOW_OFFLINE) online = false;
      }
      try { onChange?.(online); } catch (err) { console.error('[connectivity] onChange failed:', err); }
      return online;
    })().finally(() => { inflight = null; schedule(); });
    return inflight;
  };

  const onVisibility = () => {
    if (hidden()) cancel();
    else check();
  };
  const onActivity = () => {
    const wasIdle = idle();
    lastActivity = now();
    // Back from idle with nothing scheduled: check once (the network may have
    // gone while nobody was looking), which also restarts the heartbeat.
    if (wasIdle && timer == null && !inflight && !hidden()) check();
  };
  const onNetworkEvent = () => { check(); };

  const start = () => {
    win?.addEventListener('online', onNetworkEvent);
    win?.addEventListener('offline', onNetworkEvent);
    if (checkEvent) win?.addEventListener(checkEvent, onNetworkEvent);
    for (const e of ACTIVITY_EVENTS) win?.addEventListener(e, onActivity, { passive: true });
    doc?.addEventListener('visibilitychange', onVisibility);
    if (!hidden()) check();
  };

  const stop = () => {
    stopped = true;
    cancel();
    win?.removeEventListener('online', onNetworkEvent);
    win?.removeEventListener('offline', onNetworkEvent);
    if (checkEvent) win?.removeEventListener(checkEvent, onNetworkEvent);
    for (const e of ACTIVITY_EVENTS) win?.removeEventListener(e, onActivity);
    doc?.removeEventListener('visibilitychange', onVisibility);
  };

  return { start, stop, check, get online() { return online; }, get scheduled() { return timer != null; } };
}
