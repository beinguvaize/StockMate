/**
 * One place that decides whether this install bills from the local database.
 * ==========================================================================
 *
 * Until now that decision was `isElectron()`, spelled out at six separate
 * call sites in hookAdapter.js. It meant two things at once -- "is this the
 * desktop build" and "may we use the cache and the outbox" -- and once the web
 * app is allowed a local database those stop being the same question.
 *
 * So the question is asked here, once, and the gates ask this instead.
 *
 * ROLLOUT, AND WHY IT IS NOT A DATABASE FLAG
 *
 * Billing from a local copy is the kind of change that wants to go to one shop
 * first and be revocable from the counter, not from a migration. So:
 *
 *   Electron          always on. This is today's behaviour, unchanged.
 *   Web               on when the tenant is listed in VITE_LOCAL_FIRST_TENANTS,
 *                     or when someone sets the local override.
 *
 * A build-time list is a deliberately blunt instrument: switching a tenant on
 * is a deploy, switching the whole thing off is one variable. The override
 * exists so a specific machine can be tried (or taken out of the experiment)
 * without waiting for one.
 *
 * The flag is read ONCE per tenant resolution and cached, because the gates
 * are called inside render paths and on every write; re-reading localStorage
 * there would be work in the hot loop for a value that cannot change
 * mid-session without a reload.
 */

const OVERRIDE_KEY = 'sm.localFirst';

/** Resolved state. null = not configured yet, so the gates stay conservative. */
let _enabled = null;
let _tenantId = null;

/**
 * Desktop detection, moved here from hookAdapter so there is one copy.
 * UA sniffing plus the preload bridge: the bridge is the reliable half, the UA
 * covers a renderer that has not had it injected yet.
 */
export const isElectron = () => {
  if (typeof navigator === 'undefined') return false;
  return /Electron/i.test(navigator.userAgent)
    || !!(typeof window !== 'undefined' && window.electron);
};

/**
 * "Is this the desktop app's window", for UI that only the desktop shell
 * shows (the one top-bar sync control). Electron, or the Tauri shell: Tauri
 * injects __TAURI_INTERNALS__ before any page script runs (tauri-spike's
 * lib/desktop/tauri.js asks the same thing). Deliberately NOT a change to
 * isElectron(), which also decides local-first billing.
 */
export const isDesktopShell = () =>
  isElectron()
  || !!(typeof window !== 'undefined' && (window.__TAURI_INTERNALS__ || window.isTauri));

/**
 * Which top-bar control this window shows: SyncControl (the desktop one, with
 * Sync now, waiting to send and Sync Diagnostics) on the desktop shell AND on
 * a web shop with local-first saving switched on (the test list or the
 * override), because that shop has a send queue too. Every other browser
 * shows WebSyncControl (approved websync boards, 6 Dec 2026). Desktop: always
 * true, so its top bar is exactly what it was.
 */
export const showsSyncControl = () => isDesktopShell() || localFirstEnabled();

/** The per-machine override: 'on' | 'off' | null when unset. */
export function readOverride() {
  try {
    if (typeof localStorage === 'undefined') return null;
    const v = localStorage.getItem(OVERRIDE_KEY);
    return v === 'on' || v === 'off' ? v : null;
  } catch {
    // Private mode, blocked storage: no override, not an error.
    return null;
  }
}

/** Tenants switched on at build time, as a set of ids. */
export function allowlist() {
  const raw = (import.meta?.env?.VITE_LOCAL_FIRST_TENANTS ?? '').trim();
  const fromBuild = raw ? raw.split(/[,\s]+/).filter(Boolean) : [];
  return new Set([...BUILT_IN_TENANTS, ...fromBuild]);
}

/**
 * Web shops switched on in the code itself, so a first trial does not depend
 * on a hosting setting. One entry: the demo shop, which holds seeded data
 * only. Add a real shop here only on the owner's word; removing an entry (or
 * reverting this list) puts that shop back on reading straight from the
 * server. The per-machine 'off' override still wins over this list.
 */
export const BUILT_IN_TENANTS = Object.freeze([
  '3d666d92-f5b4-44c3-a811-270557ad2fc6', // demo shop
]);

/**
 * Decide, without touching module state. Exported so the rule itself is
 * testable without configuring anything.
 *
 * The override wins in both directions on purpose: 'off' must be able to take
 * a till OUT of the experiment on the spot, including a desktop one, because
 * the fallback -- read straight from the server -- is the behaviour that has
 * been running for a year.
 */
export function decideLocalFirst({ tenantId, electron, override, allow, all = false } = {}) {
  if (override === 'off') return false;
  if (override === 'on') return true;
  if (electron) return true;
  if (!tenantId) return false;
  if (all) return true;
  return (allow || new Set()).has(tenantId);
}

/**
 * Every web shop bills from the device (owner's decision, 12 Dec 2026), not
 * only the listed ones. The way back without a code change: build with
 * VITE_LOCAL_FIRST_ALL=off, and the list above decides again. One machine can
 * still be taken out with the 'off' override.
 */
export function webForAll() {
  return String(import.meta?.env?.VITE_LOCAL_FIRST_ALL ?? '').trim().toLowerCase() !== 'off';
}

/**
 * The answer for a given tenant, without touching module state: what
 * configureLocalFirst(tenantId) would set. For sign-in, which runs in
 * AuthProvider BEFORE TenantProvider has resolved (and configured) the shop,
 * so localFirstEnabled() there still holds the "no tenant" answer.
 */
export function localFirstFor(tenantId) {
  return decideLocalFirst({
    tenantId: tenantId || null,
    electron: isElectron(),
    override: readOverride(),
    allow: allowlist(),
    all: webForAll(),
  });
}

/**
 * Called when the tenant resolves (and again when it changes).
 * Returns the resolved boolean so the caller can log what it got.
 */
export function configureLocalFirst(tenantId) {
  const before = localFirstEnabled();
  _tenantId = tenantId || null;
  _enabled = decideLocalFirst({
    tenantId: _tenantId,
    electron: isElectron(),
    override: readOverride(),
    allow: allowlist(),
    all: webForAll(),
  });
  if (_enabled !== before) notifyChange();
  return _enabled;
}

/*
 * Who wants to know when the answer flips (OfflineProvider starts and stops
 * the sync engine on it). Told on a microtask, never synchronously: the flip
 * happens inside TenantProvider's render, and a listener that set React state
 * right there would be updating one component while rendering another.
 */
const _listeners = new Set();
function notifyChange() {
  if (!_listeners.size) return;
  const run = () => {
    for (const fn of [..._listeners]) {
      try { fn(); } catch (err) { console.error('[offline/mode] a local-first listener failed:', err); }
    }
  };
  if (typeof queueMicrotask === 'function') queueMicrotask(run);
  else Promise.resolve().then(run);
}

/** Subscribe to changes of localFirstEnabled(). Returns the unsubscribe. */
export function onLocalFirstChange(fn) {
  _listeners.add(fn);
  return () => { _listeners.delete(fn); };
}

/**
 * configureLocalFirst, but only when the tenant differs from the one already
 * configured (or nothing is configured yet). Safe to call during render.
 *
 * WHY DURING RENDER. It used to run only from TenantProvider's effect. React
 * runs a child's effects BEFORE its parent's, so on the commit where the
 * tenant first resolved, every screen and OfflineProvider below asked
 * localFirstEnabled() while it still held the answer for "no tenant": false on
 * the web. A web shop in the rollout then read straight from the server and
 * never started the sync engine. Asked in the provider's render, the answer is
 * right before any child renders. Desktop is unaffected: Electron's answer is
 * true before and after.
 */
export function ensureLocalFirstFor(tenantId) {
  const id = tenantId || null;
  if (_enabled !== null && _tenantId === id) return _enabled;
  return configureLocalFirst(id);
}

/**
 * The gate the rest of the offline layer asks.
 *
 * Before configureLocalFirst has run, fall back to the desktop answer rather
 * than to `false`: the desktop app queues sales at the counter, and a window
 * between boot and tenant resolution where it silently stopped doing that
 * would lose a bill and look like nothing happened.
 */
export function localFirstEnabled() {
  if (_enabled === null) return isElectron();
  return _enabled;
}

/** For tests and for the Troubleshoot menu. */
export function resetLocalFirst() {
  const before = localFirstEnabled();
  _enabled = null;
  _tenantId = null;
  if (localFirstEnabled() !== before) notifyChange();
}

export function localFirstState() {
  return { enabled: localFirstEnabled(), tenantId: _tenantId, override: readOverride() };
}

/*
 * TWO SWITCHES, NOT ONE
 *
 * "May this install keep a saved copy of what it read" and "may this install
 * queue writes to send later" used to be the same answer. They are not:
 *
 *   outboxEnabled()     offline WRITES (the outbox). Exactly localFirstEnabled():
 *                       Electron, or an allow-listed web shop. Ordinary web
 *                       never gains offline writes.
 *   readCacheEnabled()  a saved copy of READS on this device, shown at once and
 *                       always confirmed with the server before money can move
 *                       against it (lib/tableStore.js). On for ordinary web too.
 *                       'sm.readCache' = 'off' in localStorage turns it off on
 *                       one machine; no IndexedDB means off.
 *
 * Local-first installs keep their own cache path (hookAdapter's desktop
 * branch); the web read cache is the path for everyone else.
 */
const READ_CACHE_OVERRIDE_KEY = 'sm.readCache';

export function outboxEnabled() {
  return localFirstEnabled();
}

export function readCacheEnabled() {
  try {
    if (typeof localStorage !== 'undefined' && localStorage.getItem(READ_CACHE_OVERRIDE_KEY) === 'off') return false;
  } catch {
    // blocked storage: no override
  }
  return typeof indexedDB !== 'undefined';
}
