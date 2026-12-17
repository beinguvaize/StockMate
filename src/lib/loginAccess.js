/**
 * After a login is switched off, removed or switched back on, end or allow its
 * sign-in sessions (edge function login-access: a ban through the Supabase
 * admin API). Called only AFTER the users write succeeded. If this call fails
 * the write still stands: since 20270212 an off login reads and writes
 * nothing, and its last session ends when its access token expires (within
 * the hour). Never swallowed: logged, and the words are returned for the
 * screen.
 */
import { supabase } from './supabase';
import { SESSION_LATER_WORDS } from './loginState';

export const SIGN_IN_LATER_WORDS =
  'The login is switched on, but signing in may stay blocked for now. Switch it on again in a minute.';

/** The server's plain message from a failed invoke, if it sent one. */
async function serverMessage(error) {
  try {
    const body = await error?.context?.json?.();
    if (body?.message) return String(body.message);
  } catch { /* not JSON */ }
  return null;
}

/**
 * @param {string} userId the login changed
 * @param {boolean} on true after switching on, false after switching off or removing
 * @returns {Promise<string|null>} null when done; otherwise the words to show
 */
export async function syncLoginAccess(userId, on, invoke = (fn, opts) => supabase.functions.invoke(fn, opts)) {
  try {
    const { data, error } = await invoke('login-access', { body: { user_id: userId, state: on ? 'on' : 'off' } });
    if (!error && data?.ok) return null;
    const why = error ? (await serverMessage(error)) || error.message : data?.message;
    console.error('[login-access] %s %s failed:', on ? 'on' : 'off', userId, why || error || data);
    return on ? SIGN_IN_LATER_WORDS : SESSION_LATER_WORDS;
  } catch (err) {
    console.error('[login-access] %s %s failed:', on ? 'on' : 'off', userId, err);
    return on ? SIGN_IN_LATER_WORDS : SESSION_LATER_WORDS;
  }
}
