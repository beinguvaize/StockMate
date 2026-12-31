/**
 * Opening the shop while the server cannot be reached (desktop and browser).
 * ==========================================================================
 *
 * The last good server answer about the person signed in on this computer is
 * kept (their users row, their shop, and the check with its time:
 * offline/authGuard). When the server gives NO answer at start-up, that copy
 * opens their own shop, for as long as authGuard's limit allows.
 *
 * It is used only when there was no answer. When the server refuses the
 * sign-in, or says the login is off, removed or without this shop, and when
 * the person signs out, the copy is dropped (forgetSavedSignIn), so the next
 * start without internet does not open either.
 *
 * The same rules and limits in a browser. Two differences: the shop itself is
 * the one saved by lib/shellCache, and because a browser may be shared, leaving
 * also removes what was read here (clearBrowserCopy). authGuard's own store
 * answers on the desktop only, so the browser's check is kept here, under the
 * same names.
 */
import { getMeta, setMeta, clearAll } from './offline/cache.js';
import {
  isElectron, loadBootstrap, saveBootstrap, clearBootstrap, graceInfo, touchMaxSeen, isSubscriptionActive,
} from './offline/authGuard.js';
import { blockedStatus } from './offline/statusBlock.js';
import { isOffRow } from './loginState.js';
import { isServerUnreachable } from './serverReach.js';
import { readShell, dropShell } from './shellCache.js';

const DAY_MS = 24 * 60 * 60 * 1000;
const profileKey = (userId) => `cachedProfile:${userId}`;
const CHECK_KEY = 'authBootstrap';
const SEEN_KEY = 'offlineMaxSeenAt';
/** The service worker's store of server reads (pwaCaching.js, supabaseReads). */
const SAVED_READS = 'supabase-rest';
/** Set while late answers of a person who left may still be written. */
const LATE_KEY = 'sm.lateCopies';

/** The server just confirmed this person and shop: the days without internet count from now. */
export async function saveCheck(check) {
  if (isElectron()) { await saveBootstrap(check); return; }
  if (!check?.userId || !check.tenantId) return;
  const now = Date.now();
  await setMeta(CHECK_KEY, { ...check, email: check.email || null, validatedAt: now });
  await setMeta(SEEN_KEY, now);
}
const loadCheck = async () => (isElectron() ? loadBootstrap() : (await getMeta(CHECK_KEY)) || null);
export const clearCheck = () => (isElectron() ? clearBootstrap() : setMeta(CHECK_KEY, null));
/** The latest time seen before this one; raises it (authGuard touchMaxSeen). */
async function latestSeen(now) {
  if (isElectron()) return touchMaxSeen(now);
  const before = Number(await getMeta(SEEN_KEY)) || 0;
  if (now > before) await setMeta(SEEN_KEY, now);
  return before;
}
const savedShop = (userId, tenantId) => (isElectron()
  ? getMeta(`cachedTenant:${tenantId}`)
  : readShell(userId, tenantId)?.tenant);

/**
 * Did a supabase-js read come back without the server's own answer? It hands
 * a lost connection back as a value ({ data: null, error, status: 0 }), it
 * does not throw. Status 0 also covers a reply that is not from our server
 * (a Wi-Fi sign-in page in place of the data).
 */
export const gaveNoAnswer = (res) => !!res?.error && (res.status === 0 || isServerUnreachable(res.error));

/** Keep the users row the server just gave, exactly as it gave it. */
export async function rememberProfile(row) {
  if (!row?.id) return;
  await setMeta(profileKey(row.id), row);
}

/**
 * Is there no check kept for this person (any more)? forgetSavedSignIn removes
 * it first of all, so another tab can tell a sign-out or a refusal from a
 * sign-in that auth only lost.
 */
export const isForgotten = async (userId) => (await loadCheck())?.userId !== userId;

/** The server said no: this person cannot open the shop from the saved copy. */
export async function forgetSavedSignIn(userId) {
  if (!userId) return;
  if (!isElectron()) dropShell(userId);
  await setMeta(profileKey(userId), null);
  const bootstrap = await loadCheck();
  if (bootstrap?.userId === userId) await clearCheck();
}

/**
 * Browser only: remove what the person who left had read here (the service
 * worker's saved answers, and the local lists). While anything on this device
 * is not sent yet, or that cannot be checked, the lists stay as they are.
 *
 * An answer still on its way at that moment is written after this, by a screen
 * or by the service worker. So a mark stays, and clearLateCopies removes those
 * once every request of that time has ended.
 */
export async function clearBrowserCopy() {
  if (isElectron()) return;
  try { localStorage.setItem(LATE_KEY, '1'); } catch { /* blocked storage */ }
  await removeCopies();
}

/** Was something cleared here whose late answers have not been removed yet? */
export function lateCopiesDue() {
  try { return !isElectron() && localStorage.getItem(LATE_KEY) === '1'; } catch { return false; }
}

/**
 * The second round of clearBrowserCopy. `someoneIn`: a person has signed in
 * since, so only the service worker's answers go (they are read again), not
 * the lists that person is using.
 */
export async function clearLateCopies({ someoneIn = false, last = true } = {}) {
  await removeCopies({ lists: !someoneIn });
  if (last) try { localStorage.removeItem(LATE_KEY); } catch { /* blocked storage */ }
}

async function removeCopies({ lists = true } = {}) {
  try {
    if (typeof caches !== 'undefined') await caches.delete(SAVED_READS);
  } catch (err) {
    console.error('[offlineOpen] the saved server answers could not be removed:', err);
  }
  if (!lists) return;
  try {
    const { outboxSummary } = await import('./offline/outbox.js');
    const { total } = await outboxSummary();
    if (total === 0) await clearAll();
    else console.info('[offlineOpen] %d change(s) not sent yet: the local lists are kept', total);
  } catch (err) {
    console.error('[offlineOpen] could not check for unsent work, so the local lists are kept:', err);
  }
}

/**
 * The saved profile this person may open their shop with, or null and why.
 * Anything missing, unreadable or not matching means null.
 *
 * `lock` is set when the time allowed without internet is over, or the clock
 * was moved back: the app then shows its lock screen, not the shop.
 *
 * @returns {Promise<{ profile: object|null, lock: object|null, reason: string }>}
 */
export async function openFromSaved(userId, now = Date.now()) {
  const no = (reason) => ({ profile: null, lock: null, reason });
  if (!userId) return no('nobody signed in');
  const bootstrap = await loadCheck();
  if (!Number.isFinite(bootstrap?.validatedAt) || bootstrap.validatedAt <= 0) return no('no earlier check on this computer');
  if (bootstrap.userId !== userId) return no('the earlier check was for another person');
  if (!isSubscriptionActive(bootstrap)) return no('the shop was stopped');

  const profile = await getMeta(profileKey(userId));
  if (!profile || profile.id !== userId) return no('no saved profile');
  if (profile.deleted_at || isOffRow(profile)) return no('the login was off or removed');
  if (!profile.tenant_id || profile.tenant_id !== bootstrap.tenantId) return no('the saved shop does not match');

  const tenant = await savedShop(userId, profile.tenant_id);
  if (!tenant || tenant.id !== profile.tenant_id) return no('no saved shop');
  if (blockedStatus(tenant.status)) return no('the shop was stopped');

  const info = graceInfo(bootstrap, now, await latestSeen(now));
  const lock = info.expired || info.clockBack
    ? {
      reason: info.clockBack ? 'clock' : 'expired',
      graceDays: info.graceDays,
      daysOffline: Math.max(0, Math.floor((now - info.validatedAt) / DAY_MS)),
    }
    : null;
  // Roles that are not a list give no rights (and must not stop the app).
  const roles = Array.isArray(profile.roles) ? profile.roles : [];
  return { profile: { ...profile, roles, email: profile.email || bootstrap.email }, lock, reason: lock ? lock.reason : 'open' };
}
