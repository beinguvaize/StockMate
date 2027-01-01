import React, { createContext, useContext, useState, useEffect } from 'react';
import { clearReadStore } from '../lib/readStore';
import { clearAllPending } from '../lib/unsurePayments';
import { dropShell } from '../lib/shellCache';
import { supabase, probeConnectivity } from '../lib/supabase';
import { askLoginState, isOffRow, missingRowUser, signInErrorWords } from '../lib/loginState';
import { realtimeEnabled } from '../lib/realtime';
import { isRetryableAuthFailure, isServerUnreachable, withStatus } from '../lib/serverReach';
import { storedSignInUserId } from '../lib/storedSignIn';
import { networkOnly } from '../lib/networkOnly';
import {
  clearBrowserCopy, clearCheck, clearLateCopies, forgetSavedSignIn, gaveNoAnswer, isForgotten, lateCopiesDue,
  openFromSaved, rememberProfile, saveCheck,
} from '../lib/offlineOpen.js';
import { BLOCKED_STATUSES, blockedStatus, blockedMessage, actOnBlockedStatus, leaveSignOutReason } from '../lib/offline/statusBlock.js';

// Reject a pending request after `ms` so a hung network call can never
// freeze the app on the loading screen.
const withTimeout = (promise, ms = 15000, label = 'request') =>
  Promise.race([
    promise,
    new Promise((_, reject) =>
      setTimeout(() => reject(new Error(`${label} timed out`)), ms)
    ),
  ]);

const onDesktop = () => typeof navigator !== 'undefined' && /Electron/i.test(navigator.userAgent);

/**
 * How often an app opened from its saved copy asks the server again. Twice as
 * long after each read that got no answer, up to the longest; and never on the
 * same beat in every browser.
 */
const RECHECK_MS = 30000;
const RECHECK_LONGEST_MS = 5 * 60 * 1000;
const recheckPause = (failures) => Math.min(RECHECK_MS * 2 ** failures, RECHECK_LONGEST_MS) * (0.7 + 0.3 * Math.random());

/** How long a slow answer is waited for before the saved copy opens the shop meanwhile. */
const SLOW_ANSWER_MS = 4000;

/** With the shop open from the saved copy nobody waits: longer than any request may take (lib/supabase, 30 s). */
const LATE_ANSWER_MS = 35000;

/** True when `promise` ends (well or not) within the slow-answer time. */
const inTime = (promise) => Promise.race([
  promise.then(() => true, () => true),
  new Promise((r) => { setTimeout(() => r(false), SLOW_ANSWER_MS); }),
]);

/** How often an open browser tab checks its time limit without internet. */
const LIMIT_CHECK_MS = 60 * 60 * 1000;

/** How long another tab may take to get a lost sign-in back before this one closes too. */
const OTHER_TAB_WAIT_MS = 3000;

/** How long Sign out waits for the server before it goes on alone. */
const SIGN_OUT_WAIT_MS = 5000;

/**
 * The signed-in person's own row, from the server or not at all. In a browser
 * the service worker otherwise answers with a saved copy that looks like the
 * server's answer, which has no time limit and hides a refusal.
 */
const readOwnRow = (uid) => networkOnly(supabase.from('users').select('*').eq('id', uid).maybeSingle());

const SIGN_IN_KEY = 'sm-auth-token';

/**
 * The sign-in as auth keeps it, held in memory. Auth removes the stored one on
 * EVERY failed renewal except no answer and 502-504, so also on a 500 or a 429
 * (auth-js 2.x _callRefreshToken): that is not the server's no.
 */
function readStoredSignIn() {
  try {
    const raw = window.localStorage.getItem(SIGN_IN_KEY);
    const s = raw && JSON.parse(raw);
    return s?.refresh_token && s.user?.id ? { uid: s.user.id, raw, token: s.refresh_token, expiresAt: s.expires_at } : null;
  } catch { return null; }
}
const holdSession = (s) => (s?.refresh_token && s.user?.id
  ? { uid: s.user.id, raw: JSON.stringify(s), token: s.refresh_token, expiresAt: s.expires_at } : null);

// Read as this file loads: auth starts its renewal at the same moment, and a
// quick answer may have removed the stored sign-in before the app is on screen.
let storedAtLoad = readStoredSignIn();

/** Auth renews from 90 s before the end; only then can a renewal have failed. */
const renewalDue = (held) => !!held?.expiresAt && held.expiresAt * 1000 - Date.now() < 2 * 60 * 1000;

/** The server refused the renewal itself (400, 401, 403 ...), not "too busy" or an error of its own. */
const renewalRefused = (err) => {
  const status = Number(err?.status);
  return status >= 400 && status < 500 && status !== 408 && status !== 429;
};

/** At most one question about a lost sign-in in this time (auth tries by itself every 30 s). */
const ASK_WHY_EVERY_MS = 25000;

/** Remove the sign-in stored on this device. Auth's storage adapter, lock and refresh are untouched. */
function dropStoredSignIn() {
  try {
    window.localStorage.removeItem(SIGN_IN_KEY);
    window.localStorage.removeItem(`${SIGN_IN_KEY}-code-verifier`);
  } catch (err) {
    console.error('[auth] could not remove the stored sign-in:', err);
  }
}

/** The server said no (not signed in, not allowed), as opposed to an error of its own. */
const isRefusal = (err) => [401, 403].includes(Number(err?.status)) || err?.code === '42501';

export const AuthContext = createContext();

/**
 * Every sign-in (restored session or fresh login): tag the outbox with the
 * shop now signed in, and on a shop switch keep the previous shop's unsent
 * work (lib/offline/shopSwitch.js). Returns the notice to show, or null.
 * Never throws: a failure is logged and nothing is cleared.
 */
async function prepareShopForSignIn(profile) {
  let outbox;
  try {
    outbox = await import('../lib/offline/outbox.js');
  } catch (err) {
    console.error('[auth] could not load the outbox module; nothing cleared:', err);
    return null;
  }
  const ownerKey = outbox.ownerKeyFor(profile);
  try {
    const { localFirstEnabled, localFirstFor, isElectron } = await import('../lib/offline/mode.js');
    // Only where a local cache + outbox are in use. Elsewhere just record the
    // owner, so a web op queued after a failed send is tagged too.
    //
    // localFirstFor(the profile's shop) as well as localFirstEnabled(): sign-in
    // runs before TenantProvider has resolved the shop, so on the web
    // localFirstEnabled() still answered for "no shop" (false) here. A web shop
    // in the rollout then took this early return and skipped the syncNow
    // below, so bills waiting from before a reload were never sent at
    // sign-in. Desktop: isElectron() is true, same branch as before.
    if (!(isElectron() || localFirstEnabled() || localFirstFor(profile?.tenant_id))) {
      outbox.setActiveOwner(ownerKey);
      return null;
    }
    const cache = await import('../lib/offline/cache.js');
    const { handleShopSignIn } = await import('../lib/offline/shopSwitch.js');
    const res = await handleShopSignIn({
      tenantId: profile?.tenant_id || null,
      ownerKey,
      clearCache: true,
      deps: {
        getMeta: cache.getMeta,
        setMeta: cache.setMeta,
        clearAll: cache.clearAll,
        readAllOpsStrict: outbox.readAllOpsStrict,
        adoptUntaggedOps: outbox.adoptUntaggedOps,
        setActiveOwner: outbox.setActiveOwner,
        opBelongsTo: outbox.opBelongsTo,
        isBillOp: outbox.isBillOp,
      },
    });
    // The sync loop starts before sign-in resolves and skips every op while
    // no shop is signed in, so send this shop's waiting ops now.
    import('../lib/offline/syncEngine.js')
      .then(({ syncNow }) => syncNow())
      .catch((err) => console.error('[auth] sync after sign-in failed:', err));
    return res.notice;
  } catch (err) {
    console.error('[auth] shop sign-in preparation failed; nothing cleared:', err);
    outbox.setActiveOwner(ownerKey);
    return null;
  }
}

export const useAuth = () => useContext(AuthContext);

/** No shop signed in: the sync engine sends nothing until the next sign-in. */
function clearActiveOwner() {
  import('../lib/offline/outbox.js')
    .then((m) => m.setActiveOwner(null))
    .catch((err) => console.error('[auth] could not clear the outbox owner:', err));
}

export const AuthProvider = ({ children }) => {
  const [currentUser, setCurrentUser] = useState(null);
  const [session, setSession] = useState(null);
  const [loading, setLoading] = useState(true);
  // Offline past the grace window: keep the user + cache, show a lock screen.
  const [offlineLock, setOfflineLock] = useState(null);
  const tenantIdRef = React.useRef(null);
  // Desktop: the shop was stopped (suspended / cancelled / expired) while
  // signed in. Acted on by the effect below once no bill is open.
  const [statusBlock, setStatusBlock] = useState(null);
  // Shown once by ShopSwitchNotice (App.jsx) through the notification stack.
  const [shopNotice, setShopNotice] = useState(null);
  // The profile could not be READ. Not the same as "no profile": App.jsx
  // (lib/serverReach accessFailure) shows "Couldn't reach the server" when the
  // server did not answer (a gateway 504 while the database stalls, a time
  // limit) and "Couldn't check your sign-in" when it refused (401/403/42501),
  // never "not set up yet".
  const [profileReadFailure, setProfileReadFailure] = useState(null);
  // A sign-in is stored on this device, but auth could not confirm it because
  // the server did not answer (the token needed a refresh during a stall).
  // That is not "signed out": App.jsx shows "Couldn't reach the server", and
  // the profile loads when the token refreshes later (TOKEN_REFRESHED).
  const [sessionStalled, setSessionStalled] = useState(null);
  // True while the app holds a session (or a stored one) whose profile it
  // could not read; the next token refresh then reads it.
  const needsProfileRef = React.useRef(false);
  const profileLoadingRef = React.useRef(false);
  // The user the LATEST auth event (or start-up) says is signed in; null when
  // signed out. Deferred sign-in work applies a profile only while this still
  // names the same user, so a sign-out (login() refusing a stopped shop) or a
  // switch to another user during the read is never overwritten by it.
  const authUserRef = React.useRef(null);
  // Whose profile is loaded or being loaded: { uid, state: 'loading' | 'loaded' }.
  // A second SIGNED_IN for the same user (Google sign-in return) is skipped,
  // so the shop-switch step and its notice run once.
  const profileStateRef = React.useRef({ uid: null, state: null });
  // { uid, tenantId } while the shop is open from this computer's
  // saved copy because the server gave no answer. The state starts the
  // re-check below; the ref is for code that runs between renders.
  const openedOfflineRef = React.useRef(null);
  const [openedOffline, setOpenedOffline] = useState(null);
  const recheckRef = React.useRef(null);
  // { uid, dropped } from the moment this person pressed Sign out
  // until they sign in again. A read or token refresh that was still running
  // then must not bring them back; `dropped` = their stored sign-in was
  // removed here, so a refresh that writes it again is undone.
  const leftRef = React.useRef(null);
  // The latest sign-in auth held (readStoredSignIn), and the question why it
  // was removed, while that is being asked.
  const heldRef = React.useRef(null);
  const askingWhyRef = React.useRef(null);
  // Reads of this person's row in a row that got no answer (recheckPause).
  const readFailuresRef = React.useRef(0);
  // Timers that must not outlive this page.
  const timersRef = React.useRef(new Set());
  const after = React.useCallback((ms, fn) => {
    const t = setTimeout(() => { timersRef.current.delete(t); fn(); }, ms);
    timersRef.current.add(t);
  }, []);
  // Answers that were on their way when somebody left (lib/offlineOpen clearBrowserCopy).
  const clearLateSoon = React.useCallback(() => {
    if (onDesktop()) return;
    after(LATE_ANSWER_MS, () => { if (lateCopiesDue()) clearLateCopies({ someoneIn: !!authUserRef.current }); });
  }, [after]);
  // The server has answered about this person: nothing rests on the saved copy.
  const serverAnswered = React.useCallback(() => {
    needsProfileRef.current = false;
    readFailuresRef.current = 0;
    openedOfflineRef.current = null;
    setOpenedOffline(null);
    setOfflineLock(null);
  }, []);
  // In-place "Try again": the same steps as opening the app (set in the effect).
  const initSessionRef = React.useRef(null);
  const applyShopSignIn = async (profile) => {
    const notice = await prepareShopForSignIn(profile);
    if (notice) setShopNotice(notice);
  };

  // Re-validate the plan with the server and restart the offline clock.
  // Skipped (not written as ACTIVE) when the tenant row cannot be read, so a
  // failed fetch can never hide a suspended shop or grant the paid window.
  const refreshOfflineBootstrap = async (user, tenantId) => {
    if (!user?.id || !tenantId) return;
    tenantIdRef.current = tenantId;
    try {
      const { data: tenantRow, error } = await networkOnly(supabase
        .from('tenants').select('plan, status, trial_end_date').eq('id', tenantId).maybeSingle());
      if (error || !tenantRow) {
        console.warn('[auth] offline bootstrap not refreshed, tenant row unreadable:', error?.message || 'no row');
        // Answered, and this person has no such shop any more: the saved copy
        // must not open it either.
        if (!error) await clearCheck();
        return;
      }
      if (leftRef.current?.uid === user.id || authUserRef.current !== user.id) return;   // signed out meanwhile
      await saveCheck({
        userId: user.id, email: user.email, tenantId,
        subscription: {
          plan: tenantRow.plan || 'FREE',
          status: tenantRow.status || 'ACTIVE',
          // Caps the offline window at the trial's lapse (authGuard graceInfo).
          trialEndDate: tenantRow.trial_end_date || null,
        },
      });
      setOfflineLock(null);
      // Desktop: same outcome as a refused sign-in, applied once no bill is open.
      if (onDesktop()) setStatusBlock(blockedStatus(tenantRow.status));
    } catch (err) {
      console.warn('[auth] offline bootstrap refresh failed:', err);
    }
  };

  useEffect(() => {
    heldRef.current = readStoredSignIn() || storedAtLoad;
    storedAtLoad = null;
    const timers = timersRef.current;
    // 1. Initial Session check
    // Who is signed in: the users row for this session. Used on opening the
    // app, by Try again, and when a token refresh follows a stall.
    const stillSignedIn = (uid) => !!uid && authUserRef.current === uid;
    const markProfile = (uid, state) => {
      if (state === null) {
        if (profileStateRef.current.uid === uid) profileStateRef.current = { uid: null, state: null };
      } else {
        profileStateRef.current = { uid, state };
      }
    };

    // The server gave no answer: open the person's own shop from
    // the last good answer kept on this device (lib/offlineOpen.js says when
    // that is allowed). Roles are the saved ones, nothing is added to them.
    // True when the shop is open (or its lock screen is). `meanwhile`: the
    // answer may still come, so a lock screen is not shown yet.
    const openOffline = async (uid, { meanwhile = false } = {}) => {
      if (openedOfflineRef.current?.uid === uid) { markProfile(uid, 'loaded'); return true; }
      let saved;
      try {
        saved = await openFromSaved(uid);
      } catch (err) {
        console.error('[auth] the saved copy could not be checked, so it is not used:', err);
        return false;
      }
      if (!saved.profile) {
        console.warn('[auth] no answer from the server, and not opened from the saved copy: %s', saved.reason);
        return false;
      }
      if (meanwhile && saved.lock) return false;
      await applyShopSignIn(saved.profile);
      // Signed out, or another person signed in, meanwhile.
      if (!stillSignedIn(uid)) { markProfile(uid, null); return true; }
      console.info('[auth] no answer from the server: opened from the saved copy (%s)', saved.reason);
      needsProfileRef.current = true;
      setProfileReadFailure(null);
      setSessionStalled(null);
      setOfflineLock(saved.lock);
      openedOfflineRef.current = { uid, tenantId: saved.profile.tenant_id };
      setOpenedOffline(openedOfflineRef.current);
      markProfile(uid, 'loaded');
      setCurrentUser(saved.profile);
      return true;
    };

    // Keep, or drop, what a later start without internet may use.
    const keepForOffline = async (row) => {
      if (leftRef.current?.uid !== row.id && stillSignedIn(row.id)) await rememberProfile(row);
    };
    const dropForOffline = async (uid) => {
      await forgetSavedSignIn(uid);
      clearBrowserCopy();   // says itself what went wrong
      clearLateSoon();
    };

    // The answer to a read of the person's own row. The server giving no
    // answer at all is not the same as a refusal: only that may open the saved
    // copy. A gateway answer, and a lost connection, come back as `error`, not a throw.
    const answerOf = async (asked, ms) => {
      try {
        const res = withStatus(await withTimeout(asked, ms, 'profile load'));
        return { profile: res?.data || null, error: res?.error || null, noAnswer: gaveNoAnswer(res) };
      } catch (netErr) {
        return { profile: null, error: netErr, noAnswer: true };
      }
    };

    // Reads the signed-in person's row and acts on it. When the saved copy
    // opened the shop because the answer was slow, returns { later }: the same
    // read, still waited for, whose answer then counts. It is never thrown
    // away and asked again: on a line that is always slow the server's word
    // (switched off, other roles) would not arrive.
    const loadProfile = async (session) => {
      if (!session?.user) return undefined;
      const uid = session.user.id;
      markProfile(uid, 'loading');
      const asked = Promise.resolve(readOwnRow(uid));
      const isOpen = () => openedOfflineRef.current?.uid === uid;
      if (!isOpen() && !onDesktop() && !(await inTime(asked)) && await openOffline(uid, { meanwhile: true })) {
        const later = answerOf(asked, LATE_ANSWER_MS).then((answer) => (stillSignedIn(uid) ? actOnProfile(session, answer) : undefined));
        return { later };
      }
      await actOnProfile(session, await answerOf(asked, isOpen() ? LATE_ANSWER_MS : 15000));
      return undefined;
    };

    // `answer`: from answerOf.
    const actOnProfile = async (session, answer) => {
      if (session?.user) {
        markProfile(session.user.id, 'loading');
        const userEmail = session.user.email?.toLowerCase();
        const isSuperUser = userEmail === 'uvaize@hotmail.com' || userEmail === 'gladmin@ledgrpro.ca';
        let { profile } = answer;
        const { error: profileReadError, noAnswer } = answer;

        if (!profile && noAnswer) {
          if (openedOfflineRef.current) readFailuresRef.current += 1;
          if (await openOffline(session.user.id)) return;
        }

        // A removed staff member must not be able to sign in. deleteUser now
        // soft-deletes, so without this the row still loads and they keep full
        // access -- "removing" someone would only hide them from the list.
        if (profile?.deleted_at) {
          console.warn('[auth] %s was removed from this workspace', session.user.email);
          profile = null;
          serverAnswered();
          await dropForOffline(session.user.id);
          // An answer, so loaded: a second SIGNED_IN must not read it again.
          markProfile(session.user.id, 'loaded');
          setCurrentUser({
            id: session.user.id,
            email: session.user.email,
            name: session.user.email.split('@')[0],
            roles: [],
            status: 'REMOVED',
            profileMissing: true,
            accountRemoved: true,
          });
        }

        // Switched off, and its own row is still readable: same screen.
        if (!isSuperUser && isOffRow(profile)) {
          await dropForOffline(session.user.id);
          if (!stillSignedIn(session.user.id)) { markProfile(session.user.id, null); return; }
          setProfileReadFailure(null);
          serverAnswered();
          markProfile(session.user.id, 'loaded');
          setCurrentUser(missingRowUser(session.user, 'OFF'));
          return;
        }

        if (profile) {
          const openedAs = openedOfflineRef.current;
          setProfileReadFailure(null);
          serverAnswered();
          // Merge session email into profile to ensure bypass logic always has the data
          const enrichedProfile = { ...profile, email: session.user.email };

          // The offline cache + outbox are keyed per app, NOT per tenant. On a
          // shop switch the old shop's cached rows are cleared, and its unsent
          // ops are KEPT and never sent under this login (shopSwitch.js).
          await applyShopSignIn(enrichedProfile);
          // After the shop switch, which clears the previous shop's copies.
          await keepForOffline(profile);

          // Opened from the saved copy as one shop, and the server now names
          // another: start again, so no screen stays on the old one.
          if (openedAs?.uid === session.user.id && openedAs.tenantId !== profile.tenant_id) {
            window.location.reload();
            return;
          }

          // Ensure bootstrap admins always have their roles in state even if DB is out of sync
          if (isSuperUser && !enrichedProfile.roles?.includes('GLOBAL_ADMIN')) {
             enrichedProfile.roles = [...(enrichedProfile.roles || []), 'GLOBAL_ADMIN', 'OWNER'];
          }
          if (!stillSignedIn(session.user.id)) { markProfile(session.user.id, null); return; }
          setCurrentUser(enrichedProfile);
          markProfile(session.user.id, 'loaded');

          // Persist bootstrap snapshot (user + subscription) after
          // a successful ONLINE validation so subsequent launches can run
          // offline within the grace window. Fire-and-forget — never blocks UI.
          if (enrichedProfile.tenant_id) {
            refreshOfflineBootstrap(session.user, enrichedProfile.tenant_id);
          }
        } else if (profileReadError) {
          // The server did not answer, so nothing is known about this account.
          // Say that, and do not invent "not set up" or a STAFF role from it.
          console.error('[auth] profile could not be read:', profileReadError);
          markProfile(session.user.id, null);
          needsProfileRef.current = true;
          setProfileReadFailure(profileReadError);
          if (isRefusal(profileReadError)) await dropForOffline(session.user.id);
          // Refused while open from the saved copy: the server's word counts.
          if (openedOfflineRef.current) {
            openedOfflineRef.current = null;
            setOpenedOffline(null);
            setCurrentUser(null);
          }
        } else if (isSuperUser) {
          // A bootstrap admin is provisioned for real -- the row is written, so
          // the database agrees with what is in state.
          const newUserProfile = {
            id: session.user.id,
            email: session.user.email,
            name: session.user.email.split('@')[0],
            roles: ['GLOBAL_ADMIN', 'OWNER'],
            status: 'ACTIVE',
          };
          const { error: provErr } = withStatus(await supabase.from('users').upsert(newUserProfile));
          markProfile(session.user.id, 'loaded');
          if (provErr) {
            console.error('[auth] superuser provisioning failed:', provErr);
            setCurrentUser({ ...newUserProfile, roles: [], status: 'NO_PROFILE', profileMissing: true });
          } else {
            setCurrentUser(newUserProfile);
          }
        } else {
          // NO PROFILE ROW, and we are not allowed to create one.
          //
          // This used to invent a profile in memory -- roles STAFF, status
          // ACTIVE, no tenant -- and carry on as though the account were set up.
          // The app then rendered normally while the DATABASE had no record of
          // the user, so current_tenant_id() was null, is_global_admin() was
          // false, and every RLS policy denied. Reads still looked fine because
          // the cache served rows; writes matched nothing and did nothing.
          //
          // A signed-in account the database does not know about is not a
          // working account, and pretending otherwise is what made this take a
          // customer report and three fixes to find.
          // Since 20270212 a switched-off or removed login cannot read its own
          // row either; the server says which (my_login_state, caller only).
          const { state, error: stateErr } = await askLoginState(
            () => withTimeout(supabase.rpc('my_login_state'), openedOfflineRef.current ? LATE_ANSWER_MS : 15000, 'login state'));
          if (!stillSignedIn(session.user.id)) { markProfile(session.user.id, null); return; }
          if (isServerUnreachable(stateErr)) {
            // No answer: not "removed", not "not set up".
            readFailuresRef.current += 1;
            markProfile(session.user.id, null);
            needsProfileRef.current = true;
            setProfileReadFailure(stateErr);
            return;
          }
          serverAnswered();
          if (!stateErr && state !== 'ACTIVE') await dropForOffline(session.user.id);
          console.error('[auth] signed in as %s but no readable users row (state %s)',
            session.user.email, state);
          markProfile(session.user.id, 'loaded');
          setCurrentUser(missingRowUser(session.user, state));
        }
      }
    };

    // Work that goes on while the shop is already open: one at a time, and no
    // other read of the profile beside it.
    const inBackground = (work) => {
      profileLoadingRef.current = true;
      work.catch((err) => console.error('[auth] the late answer could not be used:', err))
        .finally(() => { profileLoadingRef.current = false; });
    };

    const initSession = async () => {
      try {
        const asked = withTimeout(supabase.auth.getSession(), 15000, 'getSession');
        // A stored sign-in that needs a renewal on a dead or slow line (most
        // mornings): open from the saved copy meanwhile, as for a slow read.
        const stored = storedSignInUserId();
        if (stored && !(await inTime(asked))) {
          const before = authUserRef.current;
          authUserRef.current = stored;
          if (await openOffline(stored, { meanwhile: true })) {
            inBackground((async () => { const r = await finishStart(asked, stored); await r?.later; })());
            return;
          }
          if (authUserRef.current === stored) authUserRef.current = before;
        }
        const r = await finishStart(asked);
        if (r?.later) inBackground(r.later);
      } catch (err) {
        // Network/transient failure on first load — log and proceed so the
        // app never hangs on the loading screen. User lands on login if no
        // session could be restored.
        console.error('[auth] initSession failed:', err);
      } finally {
        setLoading(false);
      }
    };

    // `openAs`: the person the shop is already open for, from the saved copy.
    const finishStart = async (asked, openAs = null) => {
      let session = null;
      let sessionErr = null;
      try {
        const res = await asked;
        session = res?.data?.session ?? null;
        sessionErr = res?.error ?? null;
      } catch (err) {
        sessionErr = err;
      }
      // Auth removed the stored sign-in while it started: the server's no, or
      // only an error of its own? askWhy does the rest.
      const held = heldRef.current;
      if (!session && !askingWhyRef.current && renewalDue(held) && !storedSignInUserId() && leftRef.current?.uid !== held.uid) askWhy(held);
      if (!session && askingWhyRef.current) { await askingWhyRef.current; return undefined; }
      // Signed out, or another person, meanwhile.
      if (openAs && !stillSignedIn(openAs)) return undefined;
      // A stored sign-in whose token needed a refresh while the server was not
      // answering: getSession timed out, or auth gave up the refresh as
      // retryable and KEPT the stored session. That used to land on Login.
      // Read-only look at storage; auth's own storage, lock and refresh are
      // untouched, and a refused refresh (auth removes the session) still
      // leads to Login.
      const storedUid = !session && isRetryableAuthFailure(sessionErr) ? storedSignInUserId() : null;
      if (storedUid) {
        console.error('[auth] stored sign-in could not be confirmed, the server did not answer:', sessionErr);
        needsProfileRef.current = true;
        authUserRef.current = storedUid;
        if (await openOffline(storedUid)) return undefined;
        setSessionStalled(sessionErr);
        return undefined;
      }
      if (sessionErr) console.error('[auth] getSession failed:', sessionErr);
      setSessionStalled(null);
      setSession(session);
      authUserRef.current = session?.user?.id ?? null;
      if (!session && lateCopiesDue()) { clearLateCopies({ last: false }); clearLateSoon(); }
      return loadProfile(session);
    };
    initSessionRef.current = initSession;

    // After a stall: the token refreshed (or auth finished starting up), so
    // read the profile that could not be read before. Deferred out of the
    // auth callback, which must not wait on a request of its own.
    const loadProfileAfterStall = (session) => {
      if (!session?.user || !needsProfileRef.current || profileLoadingRef.current || askingWhyRef.current) return;
      profileLoadingRef.current = true;
      setTimeout(async () => {
        try {
          if (!stillSignedIn(session.user.id)) return;
          setSessionStalled(null);
          await (await loadProfile(session))?.later;
        } catch (err) {
          console.error('[auth] profile load after the stall failed:', err);
          setProfileReadFailure(err);
        } finally {
          profileLoadingRef.current = false;
        }
      }, 0);
    };

    recheckRef.current = loadProfileAfterStall;

    // A sign-in, read from the users row. Runs OUTSIDE the auth callback
    // (see the listener): auth-js awaits callbacks while it holds its lock,
    // and it emits SIGNED_IN from inside that lock on the Google sign-in
    // return (and setSession). A request awaited in the callback asks auth for
    // the token, waits on the same lock, and every later request then hangs:
    // getSession never answered again.
    const onSignedIn = async (session) => {
      if (session?.user) {
        const uid = session.user.id;
        // Already loaded, or being loaded, for this user: once is enough.
        if (profileStateRef.current.uid === uid && profileStateRef.current.state) return;
        markProfile(uid, 'loading');
        const userEmail = session.user.email?.toLowerCase();
        const isSuperUser = userEmail === 'uvaize@hotmail.com' || userEmail === 'gladmin@ledgrpro.ca';
        const { data: profile, error: profileErr } = withStatus(await readOwnRow(uid));

        // Signed out (login() refused a stopped shop) or another user signed
        // in while this was read: this answer is no longer anyone's.
        if (!stillSignedIn(uid)) { markProfile(uid, null); return; }

        // Could not read it: not "no profile". Inventing a STAFF profile
        // here took away payroll edit from an owner during a stall.
        if (profileErr && !profile) {
          markProfile(uid, null);
          console.error('[auth] profile could not be read after sign-in:', profileErr);
          needsProfileRef.current = true;
          setProfileReadFailure(profileErr);
          if (isRefusal(profileErr)) await dropForOffline(uid);
          return;
        }

        // A removed staff member must not get back in. The initial getSession
        // path checks this, but a fresh credential login arrives here instead
        // — so without this check, soft-deleting someone hid them from the
        // user list while they kept their tenant, their roles and full access
        // the moment they signed in again.
        if (profile?.deleted_at) {
          console.warn('[auth] %s was removed from this workspace', session.user.email);
          serverAnswered();
          await dropForOffline(uid);
          markProfile(uid, null);
          setCurrentUser({
            id: session.user.id,
            email: session.user.email,
            name: session.user.email.split('@')[0],
            roles: [],
            status: 'REMOVED',
            profileMissing: true,
            accountRemoved: true,
          });
          return;
        }

        if (!isSuperUser && isOffRow(profile)) {
          setProfileReadFailure(null);
          setSessionStalled(null);
          serverAnswered();
          await dropForOffline(uid);
          markProfile(uid, null);
          setCurrentUser(missingRowUser(session.user, 'OFF'));
          return;
        }

        if (profile) {
          setProfileReadFailure(null);
          setSessionStalled(null);
          serverAnswered();
          const enrichedProfile = { ...profile, email: session.user.email };
          if (isSuperUser && !enrichedProfile.roles?.includes('GLOBAL_ADMIN')) {
            enrichedProfile.roles = [...(enrichedProfile.roles || []), 'GLOBAL_ADMIN', 'OWNER'];
          }
          // A fresh login without a reload (sign out, other shop signs in)
          // arrives here, not in initSession: same shop-switch handling.
          await applyShopSignIn(enrichedProfile);
          await keepForOffline(profile);
          if (!stillSignedIn(uid)) { markProfile(uid, null); return; }
          setCurrentUser(enrichedProfile);
          markProfile(uid, 'loaded');

          // Write bootstrap snapshot on every fresh SIGNED_IN so
          // grace timer resets and subscription status is current.
          if (enrichedProfile.tenant_id) {
            refreshOfflineBootstrap(session.user, enrichedProfile.tenant_id);
          }
        } else {
          // A switched-off or removed login reads no row (20270212): show
          // that, never a working-looking app. No answer: say only that.
          if (!isSuperUser) {
            const { state, error: stateErr } = await askLoginState(
              () => withTimeout(supabase.rpc('my_login_state'), 15000, 'login state'));
            if (!stillSignedIn(uid)) { markProfile(uid, null); return; }
            if (isServerUnreachable(stateErr)) {
              markProfile(uid, null);
              needsProfileRef.current = true;
              setProfileReadFailure(stateErr);
              return;
            }
            if (state === 'OFF' || state === 'REMOVED') {
              serverAnswered();
              await dropForOffline(uid);
              markProfile(uid, null);
              setCurrentUser(missingRowUser(session.user, state));
              return;
            }
          }
          markProfile(uid, 'loaded');
          setCurrentUser({
            id: session.user.id,
            email: session.user.email,
            name: session.user.email.split('@')[0],
            roles: isSuperUser ? ['GLOBAL_ADMIN', 'OWNER'] : ['STAFF'],
            status: 'ACTIVE'
          });
        }
      }
    };

    initSession();

    // Auth says the sign-in ended, or another tab of this browser removed it
    // (its Sign out had no server to tell, so auth sent no word here).
    // `kept`: only this tab closes; what is stored for all tabs stays.
    const goneFromHere = (was, { kept = false } = {}) => {
      profileStateRef.current = { uid: null, state: null };
      setCurrentUser(null);
      setProfileReadFailure(null);
      setSessionStalled(null);
      serverAnswered();
      clearActiveOwner();
      if (kept) return;
      // The web's saved copies and shop shell belong to the user who left.
      clearReadStore().catch((err) => console.error('[auth] clearing saved copies failed:', err));
      dropShell();
      if (was) dropForOffline(was).catch((err) => console.error('[auth] the saved copy could not be cleared:', err));
    };

    // Auth removed the stored sign-in at a moment when a renewal was due. Ask
    // for the renewal once more, to learn why: { session } renewed after all,
    // { refused } the server's no, { error } anything else. Then the sign-in is
    // put back, auth tries again by itself every 30 s, and what is stored here
    // stays. Runs outside the auth callback, like onSignedIn.
    //
    // The shop is closed meanwhile, not left open: without a sign-in the client
    // sends every read and every waiting bill as nobody, which the server
    // answers with empty lists and refusals.
    let askedAt = 0;
    let stalled = false;
    // Never inside auth's own event: the client's realtime part asks for the
    // session in the same event, would find this one, renew it, fail, and so on
    // without end. A refusal removes it again (below).
    const putBack = (held) => {
      try {
        if (held && !window.localStorage.getItem(SIGN_IN_KEY)) window.localStorage.setItem(SIGN_IN_KEY, held.raw);
      } catch (err) {
        console.error('[auth] the sign-in could not be put back:', err);
      }
    };
    const askWhy = (held) => {
      if (!stalled) setLoading(true);
      authUserRef.current = held.uid;
      profileStateRef.current = { uid: null, state: null };
      needsProfileRef.current = true;
      openedOfflineRef.current = null;
      setOpenedOffline(null);
      setCurrentUser(null);
      clearActiveOwner();
      const run = async () => {
        await new Promise((r) => { setTimeout(r, 0); });
        const ended = async () => leftRef.current?.uid === held.uid || heldRef.current?.uid !== held.uid || await isForgotten(held.uid);
        if (await ended()) return { refused: true };
        putBack(held);   // or the open screens would read as nobody
        if (Date.now() - askedAt < ASK_WHY_EVERY_MS) return { error: null };
        askedAt = Date.now();
        let error;
        try {
          const res = await withTimeout(supabase.auth.refreshSession({ refresh_token: held.token }), 15000, 'renewal');
          if (res?.data?.session) return { session: res.data.session };
          error = res?.error;
        } catch (err) { error = err; }
        if (renewalRefused(error) || await ended()) return { refused: true };
        console.error('[auth] the sign-in could not be renewed, and was not refused either: kept', error);
        putBack(held);
        return { error };
      };
      askingWhyRef.current = run()
        .catch((err) => {
          console.error('[auth] why the sign-in ended could not be asked:', err);
          return { refused: true };
        })
        .then(async (why) => {
          askingWhyRef.current = null;
          stalled = !why.refused && !why.session;
          if (stalled) setSessionStalled((was) => why.error || was || new Error('The server did not answer.'));
          if (why.session && stillSignedIn(held.uid)) {
            setSessionStalled(null);
            const r = await loadProfile(why.session);
            if (r?.later) inBackground(r.later);
          }
          if (why.refused && heldRef.current?.uid === held.uid) {
            heldRef.current = null;
            dropStoredSignIn();
            authUserRef.current = null;
            setSession(null);
            goneFromHere(held.uid);
          }
        })
        .catch((err) => { console.error('[auth] after the lost sign-in:', err); setProfileReadFailure(err); })
        .finally(() => setLoading(false));
    };

    // 2. Auth state listener
    const { data: { subscription } } = supabase.auth.onAuthStateChange(async (event, session) => {
      if (leftRef.current && session?.user?.id === leftRef.current.uid) {
        if (event === 'SIGNED_IN') leftRef.current = null;   // they are back
        else {
          // A refresh that was running when they signed out.
          if (leftRef.current.dropped) dropStoredSignIn();
          return;
        }
      }
      const was = authUserRef.current;
      if (session) heldRef.current = holdSession(session) || heldRef.current;
      if (event === 'SIGNED_OUT' && !(leftRef.current && leftRef.current.uid === heldRef.current?.uid)) {
        const held = heldRef.current;
        if (askingWhyRef.current) return;   // the echo of our own question
        if (renewalDue(held) && (!was || was === held.uid)) { askWhy(held); return; }
      }
      setSession(session);
      // Auth starting up without internet says "no session" while the sign-in
      // is still stored (its token could not be refreshed). Nobody signed out.
      if (session || event !== 'INITIAL_SESSION' || !storedSignInUserId()) {
        authUserRef.current = session?.user?.id ?? null;
      }

      if ((event === 'TOKEN_REFRESHED' || event === 'INITIAL_SESSION') && needsProfileRef.current) {
        loadProfileAfterStall(session);
      }

      if (event === 'TOKEN_REFRESHED') {
        // A token refresh is an online round-trip (about hourly), so an app
        // left running for weeks keeps its offline clock current.
        if (session?.user && tenantIdRef.current) refreshOfflineBootstrap(session.user, tenantIdRef.current);
        // JWT rotated but user identity unchanged — do NOT re-fetch profile.
        // Re-fetching would create a new currentUser object reference which
        // triggers TenantContext to setLoading(true) and show the loading screen.
        return;
      }

      if (event === 'SIGNED_IN') {
        setTimeout(() => {
          onSignedIn(session).catch((err) => {
            console.error('[auth] reading the profile after sign-in failed:', err);
            needsProfileRef.current = true;
            setProfileReadFailure(err);
          });
        }, 0);
      } else if (event === 'SIGNED_OUT') {
        goneFromHere(was);
      }
    });

    const otherTabLeft = (e) => {
      if (e.key !== SIGN_IN_KEY || e.newValue !== null || !authUserRef.current) return;
      const was = authUserRef.current;
      const leave = (kept) => {
        if (authUserRef.current !== was) return;
        if (!kept) leftRef.current = { uid: was, dropped: true };
        authUserRef.current = null;
        setSession(null);
        goneFromHere(was, { kept });
        // Not signed out by anyone: the next renewal in the other tab opens this one too.
        if (kept) { needsProfileRef.current = true; authUserRef.current = was; }
      };
      // A sign-out, or the server's no, forgets the saved copy: close at once.
      // Otherwise that tab may only have lost the sign-in for a moment (askWhy).
      const forgotten = () => isForgotten(was).catch(() => true);
      forgotten().then((yes) => {
        if (yes) { leave(false); return; }
        after(OTHER_TAB_WAIT_MS, async () => {
          if (askingWhyRef.current || storedSignInUserId() === was) return;
          leave(!(await forgotten()));
        });
      });
    };
    window.addEventListener('storage', otherTabLeft);
    // Closed while that question is open: do not lose the sign-in with it.
    const closing = () => { if (askingWhyRef.current && leftRef.current?.uid !== heldRef.current?.uid) putBack(heldRef.current); };
    window.addEventListener('pagehide', closing);

    return () => {
      window.removeEventListener('pagehide', closing);
      window.removeEventListener('storage', otherTabLeft);
      subscription.unsubscribe();
      timers.forEach(clearTimeout);
      timers.clear();
    };
  }, [serverAnswered, after, clearLateSoon]);

  // Open from the saved copy: ask the server again as soon as it can be
  // reached, so its answer (new roles, switched off, removed) replaces the
  // saved one without waiting for a restart.
  useEffect(() => {
    if (!openedOffline) return undefined;
    let busy = false;
    let timer = null;
    let stopped = false;
    const askAgain = async () => {
      if (busy || profileLoadingRef.current || document.visibilityState === 'hidden') return;
      busy = true;
      try {
        // As long as a slow line may take: its answers count too.
        if (!(await probeConnectivity(15000))) return;
        const { data } = await withTimeout(supabase.auth.getSession(), 15000, 'getSession');
        if (data?.session) recheckRef.current?.(data.session);
      } catch (err) {
        console.warn('[auth] asking the server again failed, will retry:', err?.message || err);
      } finally {
        busy = false;
      }
    };
    const next = () => {
      timer = setTimeout(async () => { await askAgain(); if (!stopped) next(); }, recheckPause(readFailuresRef.current));
    };
    window.addEventListener('online', askAgain);
    next();
    return () => { stopped = true; window.removeEventListener('online', askAgain); clearTimeout(timer); };
  }, [openedOffline]);

  // Browser: a tab left open without internet meets the same time limit as a
  // new start (the desktop has offline/useOfflineGrace for this).
  useEffect(() => {
    if (onDesktop() || !currentUser?.id || !currentUser.tenant_id) return undefined;
    const uid = currentUser.id;
    let gone = false;
    const check = async () => {
      try {
        const { lock } = await openFromSaved(uid);
        if (lock && !(await probeConnectivity()) && !gone) setOfflineLock(lock);
      } catch (err) {
        console.warn('[auth] the time limit without internet could not be checked:', err);
      }
    };
    const timer = setInterval(check, LIMIT_CHECK_MS);
    return () => { gone = true; clearInterval(timer); };
  }, [currentUser?.id, currentUser?.tenant_id]);

  // Realtime: watch own profile row for role/permission changes made by admin
  useEffect(() => {
    if (!currentUser?.id) return;
    // Realtime policy: see src/lib/realtime.js
    if (!realtimeEnabled('auth')) return;
    const channel = supabase
      .channel(`user-profile-${currentUser.id}`)
      .on('postgres_changes', {
        event: 'UPDATE',
        schema: 'public',
        table: 'users',
        filter: `id=eq.${currentUser.id}`,
      }, async () => {
        // Re-fetch fresh profile on any update
        const { data: profile } = await readOwnRow(currentUser.id);
        if (profile && authUserRef.current === profile.id && leftRef.current?.uid !== profile.id) {
          await rememberProfile(profile);
          const { data: { session } } = await supabase.auth.getSession();
          const userEmail = session?.user?.email?.toLowerCase();
          const isSuperUser = userEmail === 'uvaize@hotmail.com' || userEmail === 'gladmin@ledgrpro.ca';
          const enriched = { ...profile, email: session?.user?.email || currentUser.email };
          if (isSuperUser && !enriched.roles?.includes('GLOBAL_ADMIN')) {
            enriched.roles = [...(enriched.roles || []), 'GLOBAL_ADMIN', 'OWNER'];
          }
          setCurrentUser(enriched);
        }
      })
      .subscribe();
    return () => supabase.removeChannel(channel);
  }, [currentUser?.id]);

  const updateAvatar = async (avatarUrl) => {
    if (!currentUser?.id) return { error: 'Not logged in' };
    const { error } = withStatus(await supabase
      .from('users')
      .update({ avatar_url: avatarUrl })
      .eq('id', currentUser.id));
    if (!error) setCurrentUser(prev => ({ ...prev, avatar_url: avatarUrl }));
    return { error: error?.message || null };
  };

  const login = async (email, password) => {
    // Fresh sign-in always starts clean: drop any impersonation left in this
    // tab's sessionStorage — otherwise a global admin who impersonated a
    // tenant earlier gets silently dumped back into that tenant (possibly a
    // suspended one) instead of Nexus HQ.
    try {
      sessionStorage.removeItem('nexus_impersonating');
      sessionStorage.removeItem('nexus_impersonated_tenant');
    } catch (_) {/* storage unavailable — ignore */}

    const { data, error } = await supabase.auth.signInWithPassword({ email, password });
    // A switched-off login is banned by login-access: say so in plain words.
    // `code` tells Login an email that was never confirmed from a wrong password.
    if (error) return { success: false, error: signInErrorWords(error), code: error.code };

    // Subscription gate: any sign-in (web, desktop, mobile) must hit the
    // server. If the tenant is SUSPENDED / CANCELLED / EXPIRED, sign the
    // user back out so an offline cached session can't bypass billing.
    try {
      const userId = data.user?.id;
      if (userId) {
        const { data: profile } = await supabase
          .from('users')
          .select('tenant_id, roles')
          .eq('id', userId)
          .maybeSingle();

        const isGlobalAdmin = (profile?.roles || []).includes('GLOBAL_ADMIN');
        const tenantId = profile?.tenant_id;
        if (tenantId && !isGlobalAdmin) {
          const { data: tenant } = await supabase
            .from('tenants')
            .select('status, plan')
            .eq('id', tenantId)
            .maybeSingle();
          const status = String(tenant?.status || 'ACTIVE').toUpperCase();
          if (BLOCKED_STATUSES.includes(status)) {
            await supabase.auth.signOut();
            return {
              success: false,
              error: blockedMessage(status),
            };
          }
        }
      }
    } catch (gateErr) {
      // Don't lock anyone out on a transient lookup failure — RootRedirect
      // will route them and the offline guard will catch SUSPENDED state
      // on the next online launch via the bootstrap snapshot.
      console.warn('[auth] subscription gate skipped:', gateErr?.message || gateErr);
    }

    return { success: true, user: data.user };
  };

  /**
   * Sign out. When this shop has unsent work on this computer, asks first
   * (nothing is deleted either way). Callers pass an onClick event or nothing;
   * only `{ force: true }` skips the question.
   * @returns {Promise<{ signedOut: boolean }>}
   */
  const logout = async (opts) => {
    if (opts?.force !== true) {
      try {
        const { localFirstEnabled, isElectron } = await import('../lib/offline/mode.js');
        if (isElectron() || localFirstEnabled()) {
          const { outboxSummary } = await import('../lib/offline/outbox.js');
          const { confirmSignOut } = await import('../lib/offline/shopSwitch.js');
          const { proceed } = await confirmSignOut({
            readSummary: () => outboxSummary(),
            confirm: (msg) => window.confirm(msg),
          });
          if (!proceed) return { signedOut: false };
        }
      } catch (err) {
        // The check itself broke. Signing out deletes nothing, so go on, loudly.
        console.error('[auth] unsent-work check before sign-out failed:', err);
      }
    }
    // First of all this person can no longer open the shop from the
    // saved copy, whatever happens to the rest (app closed, no answer).
    const desktop = onDesktop();
    // On the closed screen ("Couldn't reach the server") nobody is in, and auth
    // may have removed the stored sign-in: then it is the one still held.
    const uid = authUserRef.current || currentUser?.id || storedSignInUserId() || heldRef.current?.uid || null;
    const drop = () => { leftRef.current = { uid, dropped: true }; dropStoredSignIn(); };
    leftRef.current = { uid, dropped: false };
    try {
      await withTimeout(forgetSavedSignIn(uid), SIGN_OUT_WAIT_MS, 'clearing the saved copy');
    } catch (err) {
      console.error('[auth] the saved copy could not be cleared before sign-out:', err);
    }
    // Closed or reloaded before the end: the stored sign-in goes too.
    window.addEventListener('pagehide', drop);
    // A sign-out that fails (the server did not answer during a stall) must
    // still sign out on this device: otherwise the stored session signs the
    // person silently back in later.
    //
    // Auth's own signOut() waits behind every sign-in check already
    // waiting on a dead line, about 15 minutes with an expired token. So it
    // gets a few seconds, and none when the shop was open from the saved copy
    // (there was no server to tell).
    let signOutErr = null;
    try {
      if (openedOfflineRef.current) throw new Error('opened without the server');
      ({ error: signOutErr } = await withTimeout(supabase.auth.signOut(), SIGN_OUT_WAIT_MS, 'sign-out'));
    } catch (err) {
      signOutErr = err;
    }
    if (signOutErr) {
      console.error('[auth] sign-out did not reach the server; removing the stored sign-in here:', signOutErr);
      drop();
      // No SIGNED_OUT event comes when auth's own sign-out failed.
      setSession(null);
    }
    authUserRef.current = null;
    profileStateRef.current = { uid: null, state: null };
    clearActiveOwner();
    // Saved copies of what this user read, and the saved shop shell: gone
    // before the next person signs in on this device.
    try { await clearReadStore(); } catch (err) { console.error('[auth] clearing saved copies failed:', err); }
    clearAllPending();   // only here: a session that merely ended keeps them
    dropShell();
    setCurrentUser(null);
    setProfileReadFailure(null);
    setSessionStalled(null);
    serverAnswered();
    // Impersonation must not outlive the session that started it.
    try {
      sessionStorage.removeItem('nexus_impersonating');
      sessionStorage.removeItem('nexus_impersonated_tenant');
    } catch (_) {/* ignore */}
    try {
      clearLateSoon();
      await withTimeout(clearBrowserCopy(), SIGN_OUT_WAIT_MS, 'clearing the lists');
    } catch (err) {
      console.error('[auth] what was read on this device could not be cleared:', err);
    }
    // Auth may still hold a refresh of the old sign-in, and the sign-out that
    // was given up: either could end the next person's sign-in. Start the app
    // again, so neither is left. The pagehide step stays until then. A browser
    // page that is not kept on this device cannot start without internet, so
    // there it waits for the line.
    if (signOutErr && (desktop || navigator.serviceWorker?.controller)) setTimeout(() => window.location.reload(), 0);
    else {
      window.removeEventListener('pagehide', drop);
      if (signOutErr) window.addEventListener('online', () => { if (!authUserRef.current) window.location.reload(); }, { once: true });
    }
    return { signedOut: true };
  };

  // Desktop: the shop was stopped while signed in. Wait until no bill is
  // open, send what is waiting, then sign out with the sign-in screen's
  // words (lib/offline/statusBlock.js). Platform admins are never signed out.
  useEffect(() => {
    if (!statusBlock || !currentUser) return undefined;
    if ((currentUser.roles || []).includes('GLOBAL_ADMIN')) return undefined;
    let busy = false;
    let done = false;
    const attempt = async () => {
      if (busy || done) return;
      busy = true;
      try {
        const outcome = await actOnBlockedStatus(statusBlock, {
          path: () => String(window.location.hash || '').replace(/^#/, '') || window.location.pathname,
          modalOpen: () => !!document.querySelector('[aria-modal="true"], [role="dialog"]'),
          sendWaiting: async () => {
            const { pushOutbox } = await import('../lib/offline/syncEngine.js');
            await withTimeout(pushOutbox(), 20000, 'send waiting changes');
          },
          leaveReason: (msg) => leaveSignOutReason(msg),
          signOut: async () => { await logout({ force: true }); },
        });
        if (outcome === 'signed-out') { done = true; setStatusBlock(null); }
      } catch (err) {
        console.error('[auth] signing out a stopped shop failed:', err);
      } finally {
        busy = false;
      }
    };
    attempt();
    const timer = setInterval(attempt, 20000);
    return () => { done = true; clearInterval(timer); };
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [statusBlock, currentUser]);

  const hasPermission = (moduleKey, action = 'view') => {
    if (!currentUser) return false;
    const roles = currentUser.roles || [];
    if (roles.includes('GLOBAL_ADMIN')) return true;
    if (roles.includes('OWNER')) return true;
    if (roles.includes('STAFF')) {
      if (action === 'view') return true;
      return ['sales', 'clients', 'daybook'].includes(moduleKey);
    }
    // SALES template — no dashboard (privacy)
    if (roles.includes('SALES')) {
      const salesModules = ['sales', 'clients', 'daybook'];
      return salesModules.includes(moduleKey);
    }
    // INVENTORY template — no dashboard (privacy)
    if (roles.includes('INVENTORY')) {
      const invModules = ['inventory', 'purchases', 'suppliers'];
      return invModules.includes(moduleKey);
    }
    // DRIVER — van sales + operations only
    if (roles.includes('DRIVER')) {
      const driverModules = ['vehicles', 'sales'];
      return driverModules.includes(moduleKey);
    }
    // CUSTOM role (and any other): respect granular permissions object
    const perms = currentUser.permissions;
    if (perms && typeof perms === 'object') {
      const mod = perms[moduleKey];
      if (mod && typeof mod === 'object') return !!mod[action];
    }
    return false;
  };

  const hasRole = (role) => {
    if (!currentUser) return false;
    const roles = currentUser.roles || [];
    if (roles.includes('GLOBAL_ADMIN')) return true;
    return roles.includes(role);
  };

  const value = {
    currentUser,
    session,
    loading,
    offlineLock,
    profileReadFailure,
    sessionStalled,
    // Try again on the "couldn't reach / couldn't check" screen: the same
    // steps as opening the app, in place (no page reload).
    retrySignInCheck: async () => { await initSessionRef.current?.(); },
    shopNotice,
    clearShopNotice: () => setShopNotice(null),
    login,
    logout,
    updateAvatar,
    hasPermission,
    hasRole,
    isAdmin: currentUser?.roles?.includes('GLOBAL_ADMIN'),
    isOwner: currentUser?.roles?.includes('OWNER') || currentUser?.roles?.includes('GLOBAL_ADMIN'),
    isSyncComplete: !loading
  };

  return <AuthContext.Provider value={value}>{children}</AuthContext.Provider>;
};
