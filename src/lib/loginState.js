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
 * then refused with Supabase's "banned" error, shown in the same words.
 */

/** The words for a switched-off login (sign-in screen and the blocked screen). */
export const OFF_WORDS = 'This login is switched off. Ask the shop owner to switch it back on.';

/** After a switch-off whose session could not be ended right away. */
export const SESSION_LATER_WORDS = 'The login is switched off. Its session on other devices will end within the hour.';

const STATES = new Set(['ACTIVE', 'OFF', 'REMOVED', 'NONE']);

/** The caller's login state; any failure (offline, old server) is NONE, logged. */
export async function readLoginState(rpc) {
  try {
    const { data, error } = await rpc('my_login_state');
    if (error) {
      console.error('[auth] my_login_state failed:', error);
      return 'NONE';
    }
    return STATES.has(data) ? data : 'NONE';
  } catch (err) {
    console.error('[auth] my_login_state failed:', err);
    return 'NONE';
  }
}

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
  if (isBannedError(err)) return OFF_WORDS;
  return err?.message || String(err || 'Could not sign in.');
}
