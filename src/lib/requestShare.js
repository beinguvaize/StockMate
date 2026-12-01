/**
 * Two screens asking the server the same question at the same moment get one
 * request.
 *
 * The Dashboard mounts a dozen data hooks at once and several of them read the
 * same table the same way (clients by useSales and usePeople, suppliers by
 * usePeople and usePurchases...). Each read costs ~265 ms of fixed overhead
 * before the database does anything, so the duplicates were pure waste.
 *
 * The rules, deliberately narrow:
 *
 *   - IN FLIGHT ONLY. A GET joins an identical GET that has not answered yet.
 *     Once it answers, the next GET goes to the server: nothing is ever served
 *     from memory after the fact, so nothing can be stale beyond the life of
 *     one request.
 *   - IDENTICAL means the same URL (query parameters in any order) AND the same
 *     Authorization and apikey headers AND the same Range/Prefer/Accept
 *     headers. Every tenant read carries tenant_id in its URL, and the token is
 *     the user, so another shop's -- or another user's -- answer cannot match.
 *   - ANY WRITE (any request that is not a GET/HEAD, except get_* read RPCs)
 *     drops every pending share, before it is sent and again when it answers:
 *     a read that started before a save is never handed to a caller asking
 *     after it.
 *   - `invalidate()` does the same on demand: an explicit Refresh calls it so
 *     the refresh always asks the server afresh.
 *   - A caller that brings its own AbortSignal is never shared (it may abort).
 *
 * Every caller gets its own clone of the response, so each can read the body.
 */

const SHARED_HEADERS = ['authorization', 'apikey', 'range', 'prefer', 'accept', 'accept-profile', 'content-profile'];

const headerValue = (headers, name) => {
  if (!headers) return '';
  if (typeof headers.get === 'function') return headers.get(name) || '';
  const hit = Object.keys(headers).find((k) => k.toLowerCase() === name);
  return hit ? String(headers[hit]) : '';
};

export function requestKey(input, init = {}) {
  const urlStr = typeof input === 'string' ? input : input?.url;
  if (!urlStr) return null;
  let url;
  try { url = new URL(urlStr); } catch (_) { return null; }
  const params = [...url.searchParams.entries()].map(([k, v]) => `${k}=${v}`).sort().join('&');
  const headers = init.headers || (typeof input === 'object' ? input.headers : null);
  const h = SHARED_HEADERS.map((n) => `${n}:${headerValue(headers, n)}`).join('|');
  return `${url.origin}${url.pathname}?${params}#${h}`;
}

const methodOf = (input, init) => String(init?.method || (typeof input === 'object' && input?.method) || 'GET').toUpperCase();

/**
 * Read-only RPCs that are POSTed but change nothing: the get_* reports, the
 * phone/web change probe (phone_sync_probe, STABLE) and the backup verdict.
 */
const READ_RPC = /\/rest\/v1\/rpc\/(get_[a-z0-9_]*|phone_sync_probe|backup_status)$/i;

/** A read that must not invalidate: GET/HEAD, and the read-only RPCs above. */
export function isRead(input, init) {
  const m = methodOf(input, init);
  if (m === 'GET' || m === 'HEAD') return true;
  const urlStr = typeof input === 'string' ? input : input?.url || '';
  return m === 'POST' && READ_RPC.test(urlStr.split('?')[0]);
}

export function createRequestShare({ fetchImpl, onWrite = null } = {}) {
  let pending = new Map();
  let joined = 0;
  let writing = 0;

  const invalidate = () => { pending = new Map(); };

  const shared = (input, init = {}) => {
    const method = methodOf(input, init);
    if (!isRead(input, init)) {
      invalidate();
      writing += 1;
      if (onWrite) onWrite();
      return Promise.resolve(fetchImpl(input, init)).finally(() => {
        writing -= 1; invalidate();
        if (onWrite) onWrite();
      });
    }
    if (method !== 'GET' || init.signal) return fetchImpl(input, init);
    const key = requestKey(input, init);
    if (!key) return fetchImpl(input, init);
    const hit = pending.get(key);
    if (hit) { joined += 1; return hit.then((r) => r.clone()); }
    const base = Promise.resolve(fetchImpl(input, init));
    const map = pending;
    map.set(key, base);
    const done = () => { if (map.get(key) === base) map.delete(key); };
    base.then(done, done);
    return base.then((r) => r.clone());
  };

  return {
    fetch: shared,
    invalidate,
    get pendingCount() { return pending.size; },
    get joinedCount() { return joined; },
    /** Writes sent and not yet answered: a save in progress. */
    get writesInFlight() { return writing; },
  };
}
