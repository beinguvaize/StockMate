/**
 * Is a sign-in stored on this device? A read-only look at the session auth
 * keeps under 'sm-auth-token' (lib/supabase.js storageKey). It never writes,
 * refreshes or locks anything: auth's own storage and refresh stay as they are.
 *
 * Used when auth could not confirm that session because the server did not
 * answer: a stored sign-in then means "couldn't reach the server", not Login.
 *
 * @returns {string|null} the stored user's id, or null when none is stored
 */
export function storedSignInUserId(storage = (typeof window !== 'undefined' ? window.localStorage : null)) {
  try {
    const raw = storage?.getItem?.('sm-auth-token');
    if (!raw) return null;
    const s = JSON.parse(raw);
    const sess = s?.currentSession || s;
    if (!sess?.refresh_token) return null;
    return sess?.user?.id || null;
  } catch (_) {
    return null;
  }
}
