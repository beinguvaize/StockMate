import { createClient } from '@supabase/supabase-js';
import { createRequestShare } from './requestShare';
import { bumpWriteEpoch } from './writeEpoch';
import { gatewayBody } from './gatewayBody';

// --- Environment-driven configuration ---
// Secrets live in Vercel/CI env vars or a local .env (gitignored) — never in source.
//
//   VITE_SUPABASE_URL       → project URL for the active environment
//   VITE_SUPABASE_ANON_KEY  → public (RLS-enforced) anon key
//
// Production deployments set these at the platform level to point at the prod
// project; local dev reads them from .env (staging project by default).

const url = import.meta.env.VITE_SUPABASE_URL || '';
const key = import.meta.env.VITE_SUPABASE_ANON_KEY || '';

export const isSupabaseConfigured = !!(url && key);

// Stale-session guard. If the VITE_SUPABASE_URL baked into this build
// differs from the URL the last cached session was issued for, the
// persisted JWT will fail on the new project (PGRST/auth returns 401).
// Detect the mismatch and wipe the supabase auth keys so the user is
// forced to sign in fresh against the current project. Cheap, runs once
// at module import.
try {
  if (typeof window !== 'undefined' && url) {
    const PROJECT_KEY = 'sm-supabase-url';
    const cachedUrl = window.localStorage.getItem(PROJECT_KEY);
    if (cachedUrl && cachedUrl !== url) {
      // Strip every supabase auth token blob so the SDK starts clean.
      Object.keys(window.localStorage)
        .filter((k) => k.startsWith('sb-') || k === 'sm-auth-token')
        .forEach((k) => window.localStorage.removeItem(k));
      console.warn('[supabase] project URL changed — cleared cached auth session');
    }
    window.localStorage.setItem(PROJECT_KEY, url);
  }
} catch (_) {/* private mode / restricted storage — ignore */}

if (!isSupabaseConfigured) {
  console.error(
    '[supabase] Missing VITE_SUPABASE_URL or VITE_SUPABASE_ANON_KEY. ' +
    'Copy .env.example to .env and fill in the values, or configure them in your deploy platform.'
  );
}

// Safety guard — loudly warn if a dev box is accidentally wired to prod.
// The prod project ref is encoded here only as a string fragment for detection;
// it's not a secret (the URL alone can't authenticate anything).
const PROD_PROJECT_REF_FRAGMENT = 'lmviftlynuhop';
if (
  typeof window !== 'undefined' &&
  window.location.hostname === 'localhost' &&
  url.includes(PROD_PROJECT_REF_FRAGMENT)
) {
  console.warn('🚨 PRODUCTION Supabase project detected on localhost! Proceed with caution.');
}

// Hard ceiling on every supabase HTTP request. Without this, a stalled
// socket (flaky wifi, captive portal, DB cold-start, desktop suspend/resume)
// leaves hooks awaiting forever and the UI stuck on "Loading…". With a
// timeout the request rejects, the hook's catch + auto-retry path kicks in,
// and the page recovers on its own.
const SUPABASE_FETCH_TIMEOUT_MS = 30000;

const rawTimedFetch = (input, init = {}) => {
  const ctrl = new AbortController();
  const timer = setTimeout(
    () => ctrl.abort(new DOMException('supabase request timed out', 'TimeoutError')),
    SUPABASE_FETCH_TIMEOUT_MS,
  );
  // Honour any caller-supplied abort signal too.
  if (init.signal) {
    if (init.signal.aborted) ctrl.abort(init.signal.reason);
    else init.signal.addEventListener('abort', () => ctrl.abort(init.signal.reason), { once: true });
  }
  return fetch(input, { ...init, signal: ctrl.signal })
    .catch((err) => {
      // No response at all (offline, DNS, timeout): let the online badge
      // re-check now rather than on its next slow interval. Never swallowed.
      requestConnectivityCheck();
      throw err;
    })
    .finally(() => clearTimeout(timer));
};

// Identical reads in flight at the same moment share one request; any write
// drops the shares (lib/requestShare.js). Every request this module and
// supabase-js make goes through here, so a save always invalidates.
const requestShare = createRequestShare({ fetchImpl: rawTimedFetch, onWrite: bumpWriteEpoch });
const timedFetch = (input, init = {}) => requestShare.fetch(input, init);
// supabase-js only: a gateway 5xx/408 body carries its status into the error
// (lib/gatewayBody). The rest* helpers below read res.status themselves.
const clientFetch = (input, init = {}) => timedFetch(input, init).then((res) => gatewayBody(res, input));

/** An explicit Refresh: the next reads go to the server, never join one in flight. */
export const invalidateRequestShare = () => requestShare.invalidate();

/** Saves sent and not yet answered (the update reload waits for these). */
export const writesInFlight = () => requestShare.writesInFlight;

export const supabase = isSupabaseConfigured
  ? createClient(url, key, {
      auth: {
        persistSession: true,
        autoRefreshToken: true,
        detectSessionInUrl: true,
        storageKey: 'sm-auth-token',
        // Bypass browser-tabs-lock to prevent AbortError: Lock broken
        lock: async (_name, _acquireTimeout, fn) => fn(),
      },
      global: { fetch: clientFetch },
    })
  : null;

// Lightweight reachability probe — hits the Supabase auth health endpoint
// (tiny, unauthenticated beyond the public anon key) with a short timeout.
// navigator.onLine is unreliable: it reports false on transient blips and can
// stay stuck false while the network is actually fine. A real probe lets the
// online indicator reflect truth and auto-recover.
//
// It is a CORS "simple request": a plain GET with no custom headers, the public
// anon key in the query string (the gateway accepts it there, exactly as the
// realtime socket sends it). An `apikey` HEADER made every probe two requests,
// an OPTIONS preflight and then the GET. If a gateway ever refuses the query
// form (401), fall back to the header once and keep using it.
let probeWithHeader = false;
export const probeConnectivity = async (timeoutMs = 4000, fetchImpl = fetch) => {
  if (!url) return false;
  const ctrl = new AbortController();
  const timer = setTimeout(() => ctrl.abort(), timeoutMs);
  try {
    const hit = (withHeader) => fetchImpl(
      withHeader ? `${url}/auth/v1/health` : `${url}/auth/v1/health?apikey=${encodeURIComponent(key)}`,
      {
        method: 'GET',
        ...(withHeader ? { headers: { apikey: key } } : {}),
        cache: 'no-store',
        credentials: 'omit',
        signal: ctrl.signal,
      },
    );
    let res = await hit(probeWithHeader);
    if (res.status === 401 && !probeWithHeader) {
      probeWithHeader = true;
      res = await hit(true);
    }
    return res.ok;
  } catch (_) {
    return false;
  } finally {
    clearTimeout(timer);
  }
};

/**
 * Ask the connectivity monitor to check now instead of waiting for its next
 * (long) interval. Fired when a request fails at the transport level, so the
 * online badge reacts to a real failed save rather than to a heartbeat.
 */
export const CONNECTIVITY_CHECK_EVENT = 'sm:connectivity-check';
export const requestConnectivityCheck = () => {
  try {
    if (typeof window !== 'undefined') window.dispatchEvent(new Event(CONNECTIVITY_CHECK_EVENT));
  } catch (_) { /* no window (tests, workers) */ }
};

// Direct PostgREST write — escape hatch around the supabase-js auth queue.
// supabase-js serializes every write behind its auth-token getter; if a token
// refresh gets stuck (long sessions, tab sleep, aborted refresh) that getter
// can deadlock and the write never even hits the network. This posts straight
// to PostgREST with the persisted access token, so a write always fires.
//
// Token strategy:
//   1. Read raw token + expires_at from localStorage (synchronous, no lock).
//   2. If token is still valid (>60s remaining) → use it immediately.
//   3. If expired/expiring → call refreshSession() with a 5s hard timeout.
//      On timeout or error → fall back to the cached token so the request
//      fires and returns a proper "JWT expired" error rather than hanging.
//   Never calls getSession() — that goes through the auth lock and can
//   deadlock on long-open Electron sessions.
/**
 * The signed-in user's access token, or NULL when there is not one.
 *
 * It used to fall back to the ANON KEY. That looks harmless -- the request is
 * still well-formed -- but an anon-key request is UNAUTHENTICATED, so auth.uid()
 * is null, current_tenant_id() is null, and every RLS policy matches nothing.
 * PostgREST then answers a PATCH that touched no rows with 204 No Content, and
 * the write reported success while doing nothing at all. That is what a customer
 * saw as "I deleted the client and it came back".
 *
 * Returning null instead lets the write fail loudly and tell the user to sign in
 * again, which is the true state of affairs.
 */
const getValidAccessToken = async () => {
  let token = null;
  let expiresAt = 0;
  try {
    const raw = window.localStorage.getItem('sm-auth-token');
    if (raw) {
      const s = JSON.parse(raw);
      const sess = s?.currentSession || s;
      token = sess?.access_token || null;
      expiresAt = sess?.expires_at || 0; // Unix seconds
    }
  } catch (_) {}

  // Fast path: token still valid with 60s buffer — no network call needed.
  if (token && expiresAt && Date.now() / 1000 < expiresAt - 60) {
    return token;
  }

  // Slow path: token expired or expiring — try to refresh, but never hang.
  if (supabase) {
    try {
      const refreshed = await Promise.race([
        supabase.auth.refreshSession(),
        new Promise((_, reject) => setTimeout(() => reject(new Error('refresh timeout')), 5000)),
      ]);
      const fresh = refreshed?.data?.session?.access_token;
      if (fresh) return fresh;
    } catch (_) { /* timeout or network failure — fall through to cached token */ }
  }

  return token;
};

/** Raised when a write is attempted with no usable session. */
const SESSION_EXPIRED = () => new Error(
  'Your session has expired. Sign in again and retry — nothing was saved.');

const restHeaders = async (extra = {}) => {
  const token = await getValidAccessToken();
  // Never send the anon key as a user bearer. See getValidAccessToken.
  if (!token) throw SESSION_EXPIRED();
  return {
    apikey: key,
    Authorization: `Bearer ${token}`,
    'Content-Type': 'application/json',
    ...extra,
  };
};

const parseRestError = async (res, fallback) => {
  let msg = fallback;
  let body = null;
  try { body = await res.json(); msg = body.message || body.details || body.hint || fallback; } catch (_) {}
  const err = new Error(msg);
  // The server's HINT code (e.g. REFUND_OVER_CREDIT) and SQLSTATE ride along
  // so a screen can branch on them; the message stays the server's words.
  if (body && typeof body === 'object') {
    if (body.hint) err.hint = body.hint;
    if (body.code) err.code = body.code;
  }
  err.status = res.status;
  return err;
};

export const restInsert = async (table, row) => {
  if (!url) return { error: new Error('Supabase not configured') };
  try {
    const res = await timedFetch(`${url}/rest/v1/${table}`, {
      method: 'POST', headers: await restHeaders({ Prefer: 'return=minimal' }), body: JSON.stringify(row),
    });
    if (!res.ok) return { error: await parseRestError(res, `Save failed (${res.status})`) };
    return { error: null };
  } catch (err) { return { error: err }; }
};

// PATCH with eq filters: restUpdate('products', { stock: 5 }, { id, tenant_id }).
/**
 * PATCH rows matching `filters`.
 *
 * `expectRow` exists because PostgREST answers a PATCH that matched NOTHING
 * with 204 No Content -- a success. So an update blocked by RLS, or aimed at a
 * row that is not there, reported success and the caller carried on believing
 * the write had landed. For a delete that is the difference between "removed"
 * and "still on the screen tomorrow". Pass it wherever the caller needs to know
 * a row actually changed.
 */
export const restUpdate = async (table, patch, filters = {}, { expectRow = false } = {}) => {
  if (!url) return { error: new Error('Supabase not configured') };
  try {
    const qs = Object.entries(filters)
      .map(([k, v]) => `${k}=eq.${encodeURIComponent(v)}`).join('&');
    const res = await timedFetch(`${url}/rest/v1/${table}?${qs}`, {
      method: 'PATCH',
      headers: await restHeaders({ Prefer: expectRow ? 'return=representation' : 'return=minimal' }),
      body: JSON.stringify(patch),
    });
    if (!res.ok) return { error: await parseRestError(res, `Update failed (${res.status})`) };
    if (expectRow) {
      // 204 means the server honoured return=minimal despite the Prefer header
      // (a proxy can strip it). That is NOT a failed update, and treating it as
      // one would report a successful delete as broken.
      if (res.status === 204) return { error: null };

      let rows = null; try { rows = await res.json(); } catch (_) { rows = null; }
      if (!Array.isArray(rows) || rows.length === 0) {
        // Say WHICH row was looked for. Without it this message is unactionable:
        // the same wording covers a row that is genuinely gone, a filter built
        // from the wrong tenant, and a permission problem, and telling them
        // apart from the outside took several rounds of guessing.
        const where = Object.entries(filters)
          .map(([k, v]) => `${k}=${v === undefined ? 'undefined' : v}`).join(', ');
        return { error: new Error(
          `No matching row was updated in ${table} (looked for ${where}). ` +
          `It may have been removed already, or you may not have permission to change it.`) };
      }
    }
    return { error: null };
  } catch (err) { return { error: err }; }
};

// Call a Postgres function (RPC) without going through the supabase-js queue.
export const restRpc = async (fn, params = {}) => {
  if (!url) return { error: new Error('Supabase not configured') };
  try {
    const res = await timedFetch(`${url}/rest/v1/rpc/${fn}`, {
      method: 'POST', headers: await restHeaders(), body: JSON.stringify(params || {}),
    });
    if (!res.ok) return { data: null, error: await parseRestError(res, `${fn} failed (${res.status})`) };
    let data = null; try { data = await res.json(); } catch (_) {}
    return { data, error: null };
  } catch (err) { return { data: null, error: err }; }
};

// ── Keep realtime alive across token refresh + tab sleep ──────────────────────
// Long-open tabs go stale because (a) on the ~hourly TOKEN_REFRESHED the new JWT
// was never re-applied to the realtime socket (it then 401s on reconnect and
// dies), and (b) a backgrounded socket isn't nudged back on return. Both make
// the page look frozen until a manual reload. Re-arm realtime in one place.
if (supabase && typeof window !== 'undefined') {
  // (1) Re-apply the fresh JWT to the realtime socket on every refresh/sign-in.
  supabase.auth.onAuthStateChange((event, session) => {
    requestShare.invalidate();   // a different user/token: nothing in flight is theirs
    const token = session?.access_token;
    if (!token) return;
    if (event === 'TOKEN_REFRESHED' || event === 'SIGNED_IN') {
      try { supabase.realtime.setAuth(token); } catch (_) {/* noop */}
    }
  });

  // (2) On tab return, re-apply auth + reconnect the socket so live updates
  //     resume without a page reload — PLUS a stall watchdog.
  //
  // The auth queue inside supabase-js can deadlock after long idle (stuck
  // token refresh). When that happens EVERY query through the client hangs
  // forever — pages sit on loading skeletons until the user manually
  // reloads. Worse, getSession() below goes through the same queue, so the
  // old recovery path hung too. The watchdog races getSession() against a
  // timeout; if it stalls while the network itself is fine (checked via a
  // raw fetch that bypasses the client), the client is wedged beyond repair
  // in-place — reload the page automatically. That's the permanent version
  // of the manual refresh users were forced to do.
  let _hiddenAt = 0;
  document.addEventListener('visibilitychange', () => {
    if (document.visibilityState === 'hidden') { _hiddenAt = Date.now(); return; }

    const hiddenFor = _hiddenAt ? Date.now() - _hiddenAt : 0;

    const canary = supabase.auth.getSession().then(({ data }) => {
      const token = data?.session?.access_token;
      if (token) { try { supabase.realtime.setAuth(token); } catch (_) {/* noop */} }
      try { supabase.realtime.connect(); } catch (_) {/* noop */}
      return true;
    }).catch(() => true); // resolved-with-error still proves the queue is alive

    // Only run the reload watchdog after a real idle period (>60s hidden) —
    // quick tab switches never trigger it.
    if (hiddenFor < 60_000) return;

    const timeout = new Promise((resolve) => setTimeout(() => resolve(false), 7000));
    Promise.race([canary, timeout]).then(async (alive) => {
      if (alive) return;
      // Queue stalled. Confirm the network is actually up before reloading,
      // so we don't reload-loop an offline laptop.
      const reachable = await probeConnectivity();
      if (reachable) {
        console.warn('[supabase] auth queue stalled after idle — auto-reloading to recover');
        window.location.reload();
      }
    });
  });
}

/**
 * Upload a product image to Supabase Storage.
 * Images are stored under {tenantId}/{filename} for tenant isolation.
 * Each tenant can only list/access photos under their own prefix.
 *
 * @param {File}   file     - The image file to upload
 * @param {string} tenantId - The current tenant's ID (used as storage prefix)
 */
export const uploadProductImage = async (file, tenantId) => {
  const BUCKET = 'product-images';
  const fileExt = file.name.split('.').pop();
  const fileName = `${Date.now()}-${Math.random().toString(36).substr(2, 9)}.${fileExt}`;
  const prefix = tenantId || 'shared';
  const filePath = `${prefix}/${fileName}`;

  const { data, error } = await supabase.storage
    .from(BUCKET)
    .upload(filePath, file, {
      cacheControl: '3600',
      upsert: false,
    });

  if (error) {
    console.error('Image upload error:', error);
    return { url: null, error: error.message };
  }

  const { data: urlData } = supabase.storage
    .from(BUCKET)
    .getPublicUrl(data.path);

  return { url: urlData.publicUrl, error: null };
};

/**
 * List recent product images for a tenant from Supabase Storage.
 * Returns array of { name, url } objects, newest first.
 *
 * @param {string} tenantId - The current tenant's ID
 * @param {number} limit    - Max photos to return (default 24)
 */
export const listTenantProductImages = async (tenantId, limit = 24) => {
  if (!tenantId || !supabase) return [];
  const BUCKET = 'product-images';
  const prefix = tenantId;

  try {
    const { data, error } = await supabase.storage
      .from(BUCKET)
      .list(prefix, {
        limit,
        sortBy: { column: 'updated_at', ascending: false },
      });

    if (error) {
      console.error('Photo library list error:', error);
      return [];
    }

    return (data || [])
      .filter(f => f.name && !f.name.endsWith('/'))
      .map(f => {
        const { data: urlData } = supabase.storage
          .from(BUCKET)
          .getPublicUrl(`${prefix}/${f.name}`);
        return { name: f.name, url: urlData.publicUrl };
      });
  } catch (err) {
    console.error('Photo library list threw:', err);
    return [];
  }
};

/**
 * Generate a DiceBear avatar URL (cartoon style, unique per seed).
 */
export const getDefaultAvatar = (seed = 'user', style = 'personas') => {
  const bg = ['b6e3f4', 'c0aede', 'd1d4f9', 'ffd5dc', 'ffdfbf', 'f0f4d8', 'b5ead7'];
  const color = bg[Math.abs([...seed].reduce((h, c) => h * 31 + c.charCodeAt(0), 0)) % bg.length];
  return `https://api.dicebear.com/9.x/${style}/svg?seed=${encodeURIComponent(seed)}&backgroundColor=${color}&radius=50`;
};

/**
 * Upload a user avatar to Supabase Storage.
 */
export const uploadAvatar = async (file, userId) => {
  const BUCKET = 'avatars';
  const ext = file.name.split('.').pop();
  const path = `${userId}/avatar-${Date.now()}.${ext}`;
  const { data, error } = await supabase.storage
    .from(BUCKET)
    .upload(path, file, { cacheControl: '3600', upsert: true });
  if (error) return { url: null, error: error.message };
  const { data: urlData } = supabase.storage.from(BUCKET).getPublicUrl(data.path);
  return { url: urlData.publicUrl, error: null };
};
