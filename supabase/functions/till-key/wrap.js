// till-key: wrapping a till's database key with a key the database never sees.
//
// Envelope (one line of text, what _till_key_escrow.wrapped_key holds):
//
//   tkw1.<kid>.<nonce>.<ciphertext>
//
//   tkw1        format label (AES-256-GCM, HKDF-SHA256 subkeys, this AAD)
//   kid         8 hex: first 4 bytes of SHA-256 of the raw wrap key, so a
//               blob says which wrap key made it (rotation)
//   nonce       12 random bytes, base64url, new for every wrap
//   ciphertext  the till key + the 16-byte GCM tag, base64url
//
// Additional authenticated data: "tkw1|<tenant id>|<till id>|<version>", so a
// blob moved to another shop, another till or another version fails to open.
//
// The raw secret (TILL_KEY_WRAP_KEY, 32 bytes, base64) is never used directly:
// HKDF gives one AES key for wrapping and one HMAC key for the duplicate
// check (a fingerprint the database compares; it cannot be reversed or
// checked without the secret).
//
// Plain WebCrypto, no Deno or npm imports: runs the same in the edge runtime
// and under vitest. Nothing here logs, and no error carries key bytes.

export const FORMAT = "tkw1";
export const KEY_MIN_BYTES = 16;
export const KEY_MAX_BYTES = 256;
export const ENVELOPE_RE = /^tkw1\.[0-9a-f]{8}\.[A-Za-z0-9_-]{16}\.[A-Za-z0-9_-]{43,363}$/;
export const FP_RE = /^[A-Za-z0-9_-]{43}$/;
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const enc = new TextEncoder();

export class TillKeyError extends Error {
  constructor(code, status = 500) {
    super(code); // the code only: never key material
    this.name = "TillKeyError";
    this.code = code;
    this.status = status;
  }
}

// ── base64 helpers (strict) ──────────────────────────────────────────────────
export function b64decode(s) {
  if (typeof s !== "string" || s.length === 0 || s.length % 4 !== 0 || !/^[A-Za-z0-9+/]+={0,2}$/.test(s)) return null;
  const bin = atob(s);
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  return out;
}
export function b64encode(bytes) {
  let bin = "";
  for (const b of bytes) bin += String.fromCharCode(b);
  return btoa(bin);
}
const b64url = (bytes) => b64encode(bytes).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
function b64urlDecode(s) {
  const std = s.replace(/-/g, "+").replace(/_/g, "/");
  return b64decode(std + "=".repeat((4 - (std.length % 4)) % 4));
}
const hex = (bytes) => Array.from(bytes, (b) => b.toString(16).padStart(2, "0")).join("");

// ── keys ─────────────────────────────────────────────────────────────────────
async function deriveKeys(raw) {
  const subtle = globalThis.crypto.subtle;
  const kid = hex(new Uint8Array(await subtle.digest("SHA-256", raw))).slice(0, 8);
  const base = await subtle.importKey("raw", raw, "HKDF", false, ["deriveKey"]);
  const hkdf = (info) => ({ name: "HKDF", hash: "SHA-256", salt: new Uint8Array(0), info: enc.encode(info) });
  const aes = await subtle.deriveKey(hkdf("bookledger till-key wrap v1"), base, { name: "AES-GCM", length: 256 }, false, ["encrypt", "decrypt"]);
  const fp = await subtle.deriveKey(hkdf("bookledger till-key fingerprint v1"), base, { name: "HMAC", hash: "SHA-256", length: 256 }, false, ["sign"]);
  return { kid, aes, fp };
}

/**
 * Reads the wrap keys. Fails closed: a missing or malformed TILL_KEY_WRAP_KEY
 * (or a malformed _PREVIOUS) throws, so nothing is ever stored unwrapped.
 */
export async function loadWrapKeys({ current, previous } = {}) {
  const cur = b64decode(typeof current === "string" ? current.trim() : current);
  if (!cur || cur.length !== 32) throw new TillKeyError("TILL_KEY_WRAP_KEY_MISSING", 503);
  const keys = { current: await deriveKeys(cur), previous: null };
  if (previous != null && String(previous).trim() !== "") {
    const prev = b64decode(String(previous).trim());
    if (!prev || prev.length !== 32) throw new TillKeyError("TILL_KEY_WRAP_KEY_PREVIOUS_INVALID", 503);
    const p = await deriveKeys(prev);
    if (p.kid !== keys.current.kid) keys.previous = p;
  }
  return keys;
}

function aad(tenantId, deviceId, version) {
  if (!UUID.test(String(tenantId)) || !UUID.test(String(deviceId)) || !Number.isInteger(version) || version < 1) {
    throw new TillKeyError("TILL_KEY_BAD_BINDING", 500);
  }
  return enc.encode(`${FORMAT}|${String(tenantId).toLowerCase()}|${String(deviceId).toLowerCase()}|${version}`);
}

function checkKey(key) {
  if (!(key instanceof Uint8Array) || key.length < KEY_MIN_BYTES || key.length > KEY_MAX_BYTES) {
    throw new TillKeyError("TILL_KEY_BAD_KEY", 400);
  }
}

/** Wraps a till key with the CURRENT wrap key for (shop, till, version). */
export async function wrapTillKey(keys, { tenantId, deviceId, version, key }) {
  checkKey(key);
  const ad = aad(tenantId, deviceId, version);
  const iv = globalThis.crypto.getRandomValues(new Uint8Array(12));
  const ct = new Uint8Array(await globalThis.crypto.subtle.encrypt(
    { name: "AES-GCM", iv, additionalData: ad, tagLength: 128 }, keys.current.aes, key));
  const env = `${FORMAT}.${keys.current.kid}.${b64url(iv)}.${b64url(ct)}`;
  if (!ENVELOPE_RE.test(env)) throw new TillKeyError("TILL_KEY_BAD_KEY", 400);
  return env;
}

/** The kid of an envelope, or null if it is not a tkw1 envelope. */
export const envelopeKid = (env) => (typeof env === "string" && ENVELOPE_RE.test(env) ? env.split(".")[1] : null);

/** Opens an envelope with whichever wrap key made it (current or previous). */
export async function unwrapTillKey(keys, { tenantId, deviceId, version, envelope }) {
  const kid = envelopeKid(envelope);
  if (!kid) throw new TillKeyError("TILL_KEY_ENVELOPE_INVALID", 500);
  const k = kid === keys.current.kid ? keys.current : (keys.previous && kid === keys.previous.kid ? keys.previous : null);
  if (!k) throw new TillKeyError("TILL_KEY_WRAP_KEY_UNKNOWN", 500);
  const ad = aad(tenantId, deviceId, version);
  const [, , ivs, cts] = envelope.split(".");
  const iv = b64urlDecode(ivs);
  const ct = b64urlDecode(cts);
  if (!iv || iv.length !== 12 || !ct || ct.length < 16 + KEY_MIN_BYTES) throw new TillKeyError("TILL_KEY_ENVELOPE_INVALID", 500);
  try {
    return new Uint8Array(await globalThis.crypto.subtle.decrypt(
      { name: "AES-GCM", iv, additionalData: ad, tagLength: 128 }, k.aes, ct));
  } catch {
    throw new TillKeyError("TILL_KEY_UNWRAP_FAILED", 500);
  }
}

/**
 * Keyed fingerprint for "is this the same key again?", made with the CURRENT
 * wrap key: after a rotation the same till key gets a new fingerprint, so the
 * till's next deposit becomes a new version wrapped with the new key.
 */
export async function keyFingerprint(keys, { deviceId, key }) {
  checkKey(key);
  if (!UUID.test(String(deviceId))) throw new TillKeyError("TILL_KEY_BAD_BINDING", 500);
  const head = enc.encode(`${FORMAT}-fp|${String(deviceId).toLowerCase()}|`);
  const msg = new Uint8Array(head.length + key.length);
  msg.set(head);
  msg.set(key, head.length);
  const mac = new Uint8Array(await globalThis.crypto.subtle.sign("HMAC", keys.current.fp, msg));
  return b64url(mac);
}
