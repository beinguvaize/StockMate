/**
 * Where to go after signing in: the page the sign-in was asked from
 * (ProtectedRoute passes it as location.state.from), but ONLY a path inside
 * this app. Anything else (another site, "//host", "/\host", a scheme, odd
 * characters, the sign-in pages themselves) is ignored, so the login page can
 * never be used as an open redirect.
 *
 * `from` is a router location ({ pathname, search, hash }) or a string.
 * Returns the path (pathname + search + hash) or null.
 */
// Any case: the router matches /LOGIN as /login.
const AUTH_PAGES = /^\/(login|register|reset-password)(\/|$|\?|#)/i;

export function safeFromPath(from) {
  let p = null;
  if (typeof from === 'string') p = from;
  else if (from && typeof from === 'object' && typeof from.pathname === 'string') {
    p = `${from.pathname}${typeof from.search === 'string' ? from.search : ''}${typeof from.hash === 'string' ? from.hash : ''}`;
  }
  if (!p || p.length > 2048) return null;
  // One leading slash, then not a second slash or a backslash (protocol-relative).
  if (!/^\/(?![/\\])/.test(p)) return null;
  // No control characters, whitespace or backslashes anywhere.
  // eslint-disable-next-line no-control-regex
  if (/[\u0000-\u001f\u007f\s\\]/.test(p)) return null;
  if (AUTH_PAGES.test(p)) return null;
  return p;
}
