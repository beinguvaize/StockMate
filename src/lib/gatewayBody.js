/**
 * A gateway's answer, made readable for supabase-js.
 * ==========================================================================
 *
 * When the database stalls, the gateway in front of PostgREST answers by
 * itself: 502/503/504, Cloudflare 520/524, an empty-body 408. postgrest-js
 * (2.99) then hands back `{ message: <the raw body> }` with no status and no
 * code: an empty body became `{ message: '' }`, which screens printed as
 * "[object Object]" and lib/writeOutcome read as "Not saved". The status is
 * only on the call's result (`{ error, status }`), which almost no caller
 * reads.
 *
 * gatewayBody() rewrites such a response, for PostgREST paths only, into a
 * JSON error body that carries the status, so the error supabase-js builds
 * from it has `status` (and a message that is the body, or "502 Bad Gateway"
 * when there is none). lib/serverReach.mayHaveCommitted then reads it as
 * "may have saved". A JSON error from PostgREST itself (it always has a
 * code) passes through untouched, as does every success and every non-REST
 * call (auth, functions, storage).
 *
 * Neutral for the offline sale queue: lib/writeOutcome.isTransportFailure
 * reads the message for "network / failed to fetch / timed out / abort" and
 * navigator.onLine. The message is the same body as before, or a status line
 * with none of those words where it used to be empty.
 */
export async function gatewayBody(res, input) {
  if (!res || res.ok) return res;
  const status = Number(res.status);
  if (!(status >= 500 || status === 408)) return res;
  const href = typeof input === 'string' ? input : (input && input.url) || '';
  if (!href.includes('/rest/v1/')) return res;

  let text = '';
  try { text = await res.clone().text(); } catch { return res; }
  try {
    const body = JSON.parse(text);
    if (body && typeof body === 'object' && !Array.isArray(body)) {
      // PostgREST's own JSON error: keep it, add the status if it has no code.
      if (body.code) return res;
      return rebuild(res, { ...body, message: String(body.message || '').trim() || statusLine(res), status });
    }
  } catch { /* not JSON: a gateway page or an empty body */ }
  const bare = text.trim();
  // Only message and status: the same shape postgrest-js built before
  // ({ message: body }), plus the status.
  return rebuild(res, {
    message: bare && bare.length <= 300 && !/^</.test(bare) ? bare : statusLine(res),
    status,
  });
}

const statusLine = (res) => `${res.status}${res.statusText ? ` ${res.statusText}` : ''}`.trim();

function rebuild(res, body) {
  const headers = new Headers(res.headers);
  headers.set('content-type', 'application/json');
  headers.delete('content-length');
  return new Response(JSON.stringify(body), { status: res.status, statusText: res.statusText, headers });
}
