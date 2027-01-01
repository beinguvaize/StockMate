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
 *
 * A few read RPCs are POSTed. The ones several screens ask at once
 * (SHARED_RPC) are shared the same way, their arguments being part of what
 * "identical" means.
 *
 * And one request is never sent at all: a table read or call that would go out
 * as nobody while this device holds a sign-in (`asNobody`).
 *
 * Reads also pass lib/readLane, which lets the Dashboard's figures go first
 * while the page opens. A write never does.
 */
import { laneOf, readLane } from './readLane.js';
import { storedSignInUserId } from './storedSignIn.js';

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

/** POSTed reads that change nothing and are asked by more than one screen at once. */
const SHARED_RPC = /\/rest\/v1\/rpc\/(get_dashboard_kpis|get_pl_ranged|get_account_balances|get_supplier_owed|backup_status)$/;
const urlOf = (input) => (typeof input === 'string' ? input : input?.url || '');

/** A read that must not invalidate: GET/HEAD, and the read-only RPCs above. */
export function isRead(input, init) {
  const m = methodOf(input, init);
  if (m === 'GET' || m === 'HEAD') return true;
  const urlStr = typeof input === 'string' ? input : input?.url || '';
  return m === 'POST' && READ_RPC.test(urlStr.split('?')[0]);
}

/**
 * Would this go out as nobody although someone is signed in here? When a
 * sign-in cannot be renewed for a while, supabase-js puts the public key in the
 * place of the person's token. The server then answers every list with "none",
 * and an update with "done" though it changed nothing. Not sent, it is what it
 * is: no connection for now, so each screen keeps what it has.
 *
 * Only /rest/v1/: signing in, renewing, signing out, codes and password reset
 * are /auth/v1/. With no sign-in stored, or one that cannot be read, it goes
 * out as before; a sign-in the server refused is no longer stored.
 */
function asNobody(input, init) {
  if (!urlOf(input).includes('/rest/v1/')) return false;
  const headers = init?.headers || (typeof input === 'object' ? input?.headers : null);
  const key = headerValue(headers, 'apikey');
  if (!key || headerValue(headers, 'authorization') !== `Bearer ${key}`) return false;
  return !!signedInHere();
}

const signedInHere = () => { try { return storedSignInUserId(); } catch { return null; } };   // storage blocked by the browser
const noConnection = (cause) => new TypeError('Failed to fetch', { cause });

export function createRequestShare({ fetchImpl, onWrite = null, lane = readLane } = {}) {
  let pending = new Map();
  let joined = 0;
  let writing = 0;

  const invalidate = () => { pending = new Map(); };

  const shared = (input, init = {}) => {
    if (asNobody(input, init)) return Promise.reject(noConnection('the sign-in is not renewed yet'));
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
    // A read belongs to the person it was asked for. Once they have left, its
    // answer is not handed on: it would be kept among the next person's lists.
    const person = urlOf(input).includes('/rest/v1/') ? signedInHere() : null;
    const left = () => !!person && signedInHere() !== person;
    const ask = () => (left() ? Promise.reject(noConnection('signed out before it was sent')) : Promise.resolve(fetchImpl(input, init)).then((res) => {
      if (left()) throw noConnection('signed out before the answer came');
      return res;
    }));
    // A caller that may abort is neither shared nor made to wait.
    if (init.signal) return ask();
    const send = () => lane.run(laneOf(urlOf(input)), ask);
    const rpc = method === 'POST' && typeof init.body === 'string' && SHARED_RPC.test(urlOf(input).split('?')[0]);
    if (method !== 'GET' && !rpc) return send();
    const urlKey = requestKey(input, init);
    if (!urlKey) return send();
    const key = rpc ? `${urlKey}#${init.body}` : urlKey;
    const hit = pending.get(key);
    if (hit) { joined += 1; return hit.then((r) => r.clone()); }
    const base = Promise.resolve(send());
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
