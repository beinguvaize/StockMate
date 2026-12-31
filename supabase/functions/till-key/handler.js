// till-key: the ONLY way a till's spare database key goes into or comes out
// of the server. See docs/till-key-escrow.md and docs/till-server-contract.md.
//
// POST { "action": "deposit", "device_id": "<uuid>", "key": "<base64 of the till key>" }
// POST { "action": "fetch",   "device_id": "<uuid>" }
// POST { "action": "revoke",  "device_id": "<uuid>", "version": 2 }   (version optional)
//
// Every database call runs with the CALLER's own sign-in (their JWT through
// the anon key), so the database still decides: shop login for deposit,
// owner + fresh sign-in + 5/hour for fetch, owner for revoke, every call
// logged. The database only ever sees and returns tkw1 envelopes; the wrap
// key lives in this function's secrets (TILL_KEY_WRAP_KEY).
//
// Key bytes are never logged and never put in an error. Every response is
// Cache-Control: no-store.
//
// Free of Deno and npm imports so it can be tested.
import {
  TillKeyError, b64decode, b64encode, keyFingerprint, loadWrapKeys, unwrapTillKey, wrapTillKey, envelopeKid,
  KEY_MIN_BYTES, KEY_MAX_BYTES,
} from "./wrap.js";

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const NO_STORE = { "Cache-Control": "no-store", Pragma: "no-cache" };
const MAX_DEPOSIT_TRIES = 3;

// Database refusal reason -> HTTP status.
const REASON_STATUS = {
  not_signed_in: 401, not_owner: 403, reauth_required: 403, rate_limited: 429, not_found: 404,
  device_unknown: 404, invalid: 400, not_wrapped: 400, version_conflict: 409,
};

function reply(cors, status, body) {
  return new Response(JSON.stringify(body), {
    status, headers: { ...cors, ...NO_STORE, "Content-Type": "application/json" },
  });
}
const fail = (cors, status, code, extra = {}) => reply(cors, status, { ok: false, code, ...extra });
const refusal = (cors, reason) =>
  fail(cors, REASON_STATUS[reason] ?? 403, `TILL_KEY_${String(reason || "refused").toUpperCase()}`, { reason });

/**
 * deps:
 *   env      { current, previous }  the two secrets' values (may be undefined)
 *   rpc      (authHeader) => (fnName, args) => Promise<{ data, error }>
 *   getUser  (authHeader) => Promise<boolean>   is this a live session?
 *   cors     headers for every response
 *   log      optional (event, fields) => void   codes only, never key bytes
 */
export async function handle(req, deps) {
  const cors = deps.cors || {};
  const log = deps.log || (() => {});
  if (req.method === "OPTIONS") return new Response(null, { status: 204, headers: { ...cors, ...NO_STORE } });
  if (req.method !== "POST") return fail(cors, 405, "TILL_KEY_METHOD");

  const authHeader = req.headers.get("Authorization") || "";
  if (!/^Bearer\s+\S+$/.test(authHeader)) return fail(cors, 401, "TILL_KEY_UNAUTHENTICATED");

  let body;
  try { body = await req.json(); } catch { return fail(cors, 400, "TILL_KEY_BAD_REQUEST"); }
  const action = body?.action;
  const deviceId = body?.device_id;
  if (!["deposit", "fetch", "revoke"].includes(action) || !UUID.test(String(deviceId || ""))) {
    return fail(cors, 400, "TILL_KEY_BAD_REQUEST");
  }

  try {
    // Fail closed BEFORE touching the database: no wrap key, no deposit/fetch.
    let keys = null;
    let tillKey = null;
    if (action !== "revoke") keys = await loadWrapKeys(deps.env || {});
    if (action === "deposit") {
      tillKey = b64decode(body.key);
      if (!tillKey || tillKey.length < KEY_MIN_BYTES || tillKey.length > KEY_MAX_BYTES) {
        return fail(cors, 400, "TILL_KEY_BAD_KEY");
      }
    }
    if (action === "revoke" && body.version != null && !(Number.isInteger(body.version) && body.version >= 1)) {
      return fail(cors, 400, "TILL_KEY_BAD_REQUEST");
    }

    if (!(await deps.getUser(authHeader))) return fail(cors, 401, "TILL_KEY_UNAUTHENTICATED");
    const rpc = deps.rpc(authHeader);
    const call = async (fn, args) => {
      const { data, error } = await rpc(fn, args);
      if (error) {
        log("rpc_error", { fn, code: error.code ?? null });
        throw new TillKeyError("TILL_KEY_SERVER_ERROR", 502);
      }
      return data;
    };

    if (action === "deposit") {
      const fp = await keyFingerprint(keys, { deviceId, key: tillKey });
      for (let attempt = 1; attempt <= MAX_DEPOSIT_TRIES; attempt++) {
        const ready = await call("till_key_deposit", { p_device_id: deviceId, p_key_fp: fp });
        if (!ready?.ok) return refusal(cors, ready?.reason);
        if (ready.duplicate) return reply(cors, 200, { ok: true, duplicate: true, version: ready.version });
        const version = ready.next_version;
        const envelope = await wrapTillKey(keys, { tenantId: ready.tenant_id, deviceId, version, key: tillKey });
        const done = await call("till_key_deposit", {
          p_device_id: deviceId, p_key_fp: fp, p_version: version, p_wrapped_key: envelope,
        });
        if (done?.ok) {
          return reply(cors, 200, { ok: true, duplicate: !!done.duplicate, version: done.version, kid: keys.current.kid });
        }
        if (done?.reason !== "version_conflict") return refusal(cors, done?.reason);
      }
      return fail(cors, 409, "TILL_KEY_VERSION_CONFLICT", { reason: "version_conflict" });
    }

    if (action === "fetch") {
      const r = await call("till_key_fetch", { p_device_id: deviceId });
      if (!r?.ok) return refusal(cors, r?.reason);
      const out = [];
      for (const k of r.keys || []) {
        const kid = envelopeKid(k.wrapped_key);
        try {
          const raw = await unwrapTillKey(keys, {
            tenantId: r.tenant_id, deviceId, version: k.version, envelope: k.wrapped_key,
          });
          out.push({ version: k.version, key: b64encode(raw), kid, deposited_at: k.deposited_at,
                     rewrap_due: kid !== keys.current.kid });
        } catch (e) {
          const code = e instanceof TillKeyError ? e.code : "TILL_KEY_UNWRAP_FAILED";
          log("unwrap_failed", { version: k.version, code });
          out.push({ version: k.version, kid, deposited_at: k.deposited_at, error: code });
        }
      }
      return reply(cors, 200, { ok: true, device_id: deviceId, keys: out, usable: out.filter((k) => k.key).length });
    }

    // revoke: touches no key material, so it works without the wrap key.
    const r = await call("till_key_revoke", { p_device_id: deviceId, p_version: body.version ?? null });
    if (!r?.ok) return refusal(cors, r?.reason);
    return reply(cors, 200, { ok: true });
  } catch (e) {
    if (e instanceof TillKeyError) {
      log("refused", { code: e.code });
      return fail(cors, e.status, e.code);
    }
    log("error", { name: e?.name ?? "Error" }); // never e.message: keep anything key-shaped out of logs
    return fail(cors, 500, "TILL_KEY_SERVER_ERROR");
  }
}
