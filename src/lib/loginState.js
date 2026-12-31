/**
 * A login that the shop switched off or removed (20270212 / 20270214).
 *
 * Since 20270212 such a login cannot read its own users row, so the app
 * cannot tell "switched off" from "never set up" by reading it. The server
 * answers that one question for the caller only: my_login_state() returns
 * ACTIVE | OFF | REMOVED | NONE and nothing else.
 *
 * Switching a login off also ends its sign-in sessions (edge function
 * login-access: a ban through the Supabase admin API). Signing in again is
 * then refused with Supabase's "banned" error (BANNED_WORDS).
 */

import { withStatus } from './serverReach.js';

/** The words for a switched-off login (the blocked screen). */
export const OFF_WORDS = 'This login is switched off. Ask the shop owner to switch it back on.';

/**
 * What a removed login can really do. The address keeps its sign-in login, so
 * dynamic-service refuses to create it again ("already registered"), and a
 * removed login is not in the owner's list to switch on: another address works.
 */
export const REMOVED_WORDS =
  'If this was not intended, ask the owner to add you with another email address in Settings, Users & roles. The removed address cannot be added again.';

/** A refused (banned) sign-in: Supabase does not say whether it was switched off or removed. */
export const BANNED_WORDS =
  'This login was switched off or removed by the shop. Ask the shop owner to switch it back on, or, if it was removed, to add you with another email address.';

/** After a switch-off whose session could not be ended right away. */
export const SESSION_LATER_WORDS = 'The login is switched off. Its session on other devices will end within the hour.';

const STATES = new Set(['ACTIVE', 'OFF', 'REMOVED', 'NONE']);

/**
 * The caller's login state, with what went wrong when it could not be asked.
 * The state is NONE then, so a caller that must not guess looks at `error`
 * (the server did not answer: neither "removed" nor "not set up").
 */
export async function askLoginState(rpc) {
  try {
    const { data, error } = withStatus(await rpc('my_login_state'));
    if (error) {
      console.error('[auth] my_login_state failed:', error);
      return { state: 'NONE', error };
    }
    return { state: STATES.has(data) ? data : 'NONE', error: null };
  } catch (err) {
    console.error('[auth] my_login_state failed:', err);
    return { state: 'NONE', error: err };
  }
}

/** The caller's login state; any failure (offline, old server) is NONE, logged. */
export async function readLoginState(rpc) {
  return (await askLoginState(rpc)).state;
}

/**
 * A users row that says the login is switched off: the server's off rule
 * (20270212), any case or spacing. A login that can still read its own row
 * must land on the same screen as one that cannot.
 */
export const isOffRow = (row) => String(row?.status || '').replace(/\s/g, '').toUpperCase() === 'INACTIVE';

/** The signed-in user shown when there is no readable users row. */
export function missingRowUser(sessionUser, state) {
  const base = {
    id: sessionUser.id,
    email: sessionUser.email,
    name: String(sessionUser.email || '').split('@')[0],
    roles: [],
    profileMissing: true,
  };
  if (state === 'OFF') return { ...base, status: 'OFF', accountOff: true };
  if (state === 'REMOVED') return { ...base, status: 'REMOVED', accountRemoved: true };
  return { ...base, status: 'NO_PROFILE' };
}

/** Supabase refuses a banned user's sign-in with code user_banned. */
export function isBannedError(err) {
  if (!err) return false;
  const code = String(err.code || err.error_code || '').toLowerCase();
  return code === 'user_banned' || /\buser is banned\b/i.test(String(err.message || err));
}

/** The words for a refused sign-in. */
export function signInErrorWords(err) {
  if (isBannedError(err)) return BANNED_WORDS;
  return err?.message || String(err || 'Could not sign in.');
}
