/**
 * Desktop: opening the shop while the server cannot be reached.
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
 * Everything here is a no-op, or answers "not open", outside the desktop app.
 */
import { getMeta, setMeta } from './offline/cache.js';
import {
  isElectron, loadBootstrap, clearBootstrap, graceInfo, touchMaxSeen, isSubscriptionActive,
} from './offline/authGuard.js';
import { blockedStatus } from './offline/statusBlock.js';
import { isOffRow } from './loginState.js';
import { isServerUnreachable } from './serverReach.js';

const DAY_MS = 24 * 60 * 60 * 1000;
const profileKey = (userId) => `cachedProfile:${userId}`;

/**
 * Did a supabase-js read come back without the server's own answer? It hands
 * a lost connection back as a value ({ data: null, error, status: 0 }), it
 * does not throw. Status 0 also covers a reply that is not from our server
 * (a Wi-Fi sign-in page in place of the data).
 */
export const gaveNoAnswer = (res) => !!res?.error && (res.status === 0 || isServerUnreachable(res.error));

/** Keep the users row the server just gave, exactly as it gave it. */
export async function rememberProfile(row) {
  if (!isElectron() || !row?.id) return;
  await setMeta(profileKey(row.id), row);
}

/** The server said no: this person cannot open the shop from the saved copy. */
export async function forgetSavedSignIn(userId) {
  if (!isElectron() || !userId) return;
  await setMeta(profileKey(userId), null);
  const bootstrap = await loadBootstrap();
  if (bootstrap?.userId === userId) await clearBootstrap();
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
  if (!isElectron() || !userId) return no('not desktop');
  const bootstrap = await loadBootstrap();
  if (!Number.isFinite(bootstrap?.validatedAt) || bootstrap.validatedAt <= 0) return no('no earlier check on this computer');
  if (bootstrap.userId !== userId) return no('the earlier check was for another person');
  if (!isSubscriptionActive(bootstrap)) return no('the shop was stopped');

  const profile = await getMeta(profileKey(userId));
  if (!profile || profile.id !== userId) return no('no saved profile');
  if (profile.deleted_at || isOffRow(profile)) return no('the login was off or removed');
  if (!profile.tenant_id || profile.tenant_id !== bootstrap.tenantId) return no('the saved shop does not match');

  const tenant = await getMeta(`cachedTenant:${profile.tenant_id}`);
  if (!tenant || tenant.id !== profile.tenant_id) return no('no saved shop');
  if (blockedStatus(tenant.status)) return no('the shop was stopped');

  const info = graceInfo(bootstrap, now, await touchMaxSeen(now));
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
