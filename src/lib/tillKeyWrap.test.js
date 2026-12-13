// till-key edge function (option A key escrow): the wrap/unwrap crypto and the
// request handler, run with fakes. Same WebCrypto API as the Deno edge runtime.
// Every key here is random and made in the test; nothing reaches a server.
import { describe, it, expect } from 'vitest';
import {
  loadWrapKeys, wrapTillKey, unwrapTillKey, keyFingerprint, envelopeKid, b64encode, ENVELOPE_RE, FP_RE, TillKeyError,
} from '../../supabase/functions/till-key/wrap.js';
import { handle } from '../../supabase/functions/till-key/handler.js';

const rnd = (n) => crypto.getRandomValues(new Uint8Array(n));
const secret = () => b64encode(rnd(32));
const T = '11111111-2222-4333-8444-555555555555';
const T2 = '99999999-2222-4333-8444-555555555555';
const D = 'aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee';
const D2 = 'aaaaaaaa-bbbb-4ccc-8ddd-ffffffffffff';
const code = async (p) => { try { await p; return 'no error'; } catch (e) { return e instanceof TillKeyError ? e.code : `other:${e?.name}`; } };

describe('wrap / unwrap', () => {
  it('round trip, envelope shape, fresh nonce each time', async () => {
    const keys = await loadWrapKeys({ current: secret() });
    const key = rnd(32);
    const env = await wrapTillKey(keys, { tenantId: T, deviceId: D, version: 1, key });
    expect(env).toMatch(ENVELOPE_RE);
    expect(envelopeKid(env)).toBe(keys.current.kid);
    expect(env).not.toContain(b64encode(key).replace(/=+$/, '').slice(0, 20));
    const back = await unwrapTillKey(keys, { tenantId: T, deviceId: D, version: 1, envelope: env });
    expect(Array.from(back)).toEqual(Array.from(key));
    const env2 = await wrapTillKey(keys, { tenantId: T, deviceId: D, version: 1, key });
    expect(env2).not.toBe(env);
  });

  it('wrong AAD fails: other shop, other till, other version', async () => {
    const keys = await loadWrapKeys({ current: secret() });
    const env = await wrapTillKey(keys, { tenantId: T, deviceId: D, version: 2, key: rnd(32) });
    expect(await code(unwrapTillKey(keys, { tenantId: T2, deviceId: D, version: 2, envelope: env }))).toBe('TILL_KEY_UNWRAP_FAILED');
    expect(await code(unwrapTillKey(keys, { tenantId: T, deviceId: D2, version: 2, envelope: env }))).toBe('TILL_KEY_UNWRAP_FAILED');
    expect(await code(unwrapTillKey(keys, { tenantId: T, deviceId: D, version: 1, envelope: env }))).toBe('TILL_KEY_UNWRAP_FAILED');
  });

  it('tampered ciphertext or nonce fails', async () => {
    const keys = await loadWrapKeys({ current: secret() });
    const env = await wrapTillKey(keys, { tenantId: T, deviceId: D, version: 1, key: rnd(32) });
    const parts = env.split('.');
    const flip = (s, i) => s.slice(0, i) + (s[i] === 'A' ? 'B' : 'A') + s.slice(i + 1);
    const badCt = [parts[0], parts[1], parts[2], flip(parts[3], 5)].join('.');
    const badIv = [parts[0], parts[1], flip(parts[2], 3), parts[3]].join('.');
    expect(await code(unwrapTillKey(keys, { tenantId: T, deviceId: D, version: 1, envelope: badCt }))).toBe('TILL_KEY_UNWRAP_FAILED');
    expect(await code(unwrapTillKey(keys, { tenantId: T, deviceId: D, version: 1, envelope: badIv }))).toBe('TILL_KEY_UNWRAP_FAILED');
    expect(await code(unwrapTillKey(keys, { tenantId: T, deviceId: D, version: 1, envelope: 'plain-key' }))).toBe('TILL_KEY_ENVELOPE_INVALID');
  });

  it('wrong wrap key fails (unknown kid, and same kid forged onto another key)', async () => {
    const a = await loadWrapKeys({ current: secret() });
    const b = await loadWrapKeys({ current: secret() });
    const env = await wrapTillKey(a, { tenantId: T, deviceId: D, version: 1, key: rnd(32) });
    expect(await code(unwrapTillKey(b, { tenantId: T, deviceId: D, version: 1, envelope: env }))).toBe('TILL_KEY_WRAP_KEY_UNKNOWN');
    const forged = env.replace(`.${a.current.kid}.`, `.${b.current.kid}.`);
    expect(await code(unwrapTillKey(b, { tenantId: T, deviceId: D, version: 1, envelope: forged }))).toBe('TILL_KEY_UNWRAP_FAILED');
  });

  it('rotation: old envelopes open with PREVIOUS, new wraps use the new key, fingerprint changes', async () => {
    const oldS = secret(); const newS = secret();
    const before = await loadWrapKeys({ current: oldS });
    const key = rnd(32);
    const oldEnv = await wrapTillKey(before, { tenantId: T, deviceId: D, version: 1, key });
    const fpOld = await keyFingerprint(before, { deviceId: D, key });
    const after = await loadWrapKeys({ current: newS, previous: oldS });
    expect(Array.from(await unwrapTillKey(after, { tenantId: T, deviceId: D, version: 1, envelope: oldEnv }))).toEqual(Array.from(key));
    const newEnv = await wrapTillKey(after, { tenantId: T, deviceId: D, version: 2, key });
    expect(envelopeKid(newEnv)).toBe(after.current.kid);
    expect(envelopeKid(newEnv)).not.toBe(envelopeKid(oldEnv));
    expect(await keyFingerprint(after, { deviceId: D, key })).not.toBe(fpOld);
    const dropped = await loadWrapKeys({ current: newS });
    expect(await code(unwrapTillKey(dropped, { tenantId: T, deviceId: D, version: 1, envelope: oldEnv }))).toBe('TILL_KEY_WRAP_KEY_UNKNOWN');
  });

  it('fingerprint: stable for the same key and till, differs otherwise, not the key', async () => {
    const keys = await loadWrapKeys({ current: secret() });
    const key = rnd(32);
    const fp = await keyFingerprint(keys, { deviceId: D, key });
    expect(fp).toMatch(FP_RE);
    expect(await keyFingerprint(keys, { deviceId: D, key })).toBe(fp);
    expect(await keyFingerprint(keys, { deviceId: D2, key })).not.toBe(fp);
    expect(await keyFingerprint(keys, { deviceId: D, key: rnd(32) })).not.toBe(fp);
  });

  it('missing or malformed secret fails closed', async () => {
    expect(await code(loadWrapKeys({}))).toBe('TILL_KEY_WRAP_KEY_MISSING');
    expect(await code(loadWrapKeys({ current: '' }))).toBe('TILL_KEY_WRAP_KEY_MISSING');
    expect(await code(loadWrapKeys({ current: b64encode(rnd(16)) }))).toBe('TILL_KEY_WRAP_KEY_MISSING');
    expect(await code(loadWrapKeys({ current: 'not base64!' }))).toBe('TILL_KEY_WRAP_KEY_MISSING');
    expect(await code(loadWrapKeys({ current: secret(), previous: 'short' }))).toBe('TILL_KEY_WRAP_KEY_PREVIOUS_INVALID');
  });

  it('refuses keys outside 16..256 bytes', async () => {
    const keys = await loadWrapKeys({ current: secret() });
    expect(await code(wrapTillKey(keys, { tenantId: T, deviceId: D, version: 1, key: rnd(15) }))).toBe('TILL_KEY_BAD_KEY');
    expect(await code(wrapTillKey(keys, { tenantId: T, deviceId: D, version: 1, key: rnd(257) }))).toBe('TILL_KEY_BAD_KEY');
    const big = await wrapTillKey(keys, { tenantId: T, deviceId: D, version: 1, key: rnd(256) });
    expect(big).toMatch(ENVELOPE_RE);
    expect(big.length).toBeLessThanOrEqual(394); // the database's length cap
  });
});

// ── handler, with a fake database that keeps the same rules as the SQL ────
function fakeDb({ tenant = T, owner = true } = {}) {
  const rows = [];
  const calls = [];
  const rpc = () => async (fn, a) => {
    calls.push({ fn, args: a });
    if (fn === 'till_key_deposit') {
      if (a.p_wrapped_key != null && !ENVELOPE_RE.test(a.p_wrapped_key)) return { data: { ok: false, reason: 'not_wrapped' } };
      const dup = rows.find((r) => r.fp === a.p_key_fp);
      if (dup) return { data: { ok: true, duplicate: true, version: dup.version } };
      const next = rows.length + 1;
      if (a.p_wrapped_key == null) return { data: { ok: true, duplicate: false, ready: true, tenant_id: tenant, next_version: next } };
      if (a.p_version !== next) return { data: { ok: false, reason: 'version_conflict', next_version: next } };
      rows.push({ version: next, wrapped_key: a.p_wrapped_key, fp: a.p_key_fp, deposited_at: 'now' });
      return { data: { ok: true, duplicate: false, version: next } };
    }
    if (fn === 'till_key_fetch') {
      if (!owner) return { data: { ok: false, reason: 'not_owner' } };
      if (!rows.length) return { data: { ok: false, reason: 'not_found' } };
      return { data: { ok: true, tenant_id: tenant, device_id: a.p_device_id, keys: [...rows].reverse() } };
    }
    if (fn === 'till_key_revoke') return { data: { ok: true } };
    return { data: null, error: { code: 'PGRST202', message: 'no such function' } };
  };
  return { rows, calls, rpc };
}
const req = (body, { method = 'POST', auth = 'Bearer user.jwt.here' } = {}) => new Request('http://x/till-key', {
  method, headers: { ...(auth ? { Authorization: auth } : {}), 'Content-Type': 'application/json' },
  body: method === 'POST' ? (typeof body === 'string' ? body : JSON.stringify(body)) : undefined,
});
const deps = (db, env, logs = []) => ({ env, rpc: db.rpc, getUser: async () => true, cors: {}, log: (e, f) => logs.push(JSON.stringify({ e, ...f })) });

describe('till-key handler', () => {
  it('deposit wraps, database only sees the envelope; same key again is a duplicate; fetch gives it back no-store', async () => {
    const env = { current: secret() };
    const db = fakeDb();
    const logs = [];
    const key = b64encode(rnd(32));
    let res = await handle(req({ action: 'deposit', device_id: D, key }), deps(db, env, logs));
    expect(res.status).toBe(200);
    expect(res.headers.get('Cache-Control')).toBe('no-store');
    expect(await res.json()).toMatchObject({ ok: true, duplicate: false, version: 1 });
    expect(db.rows[0].wrapped_key).toMatch(ENVELOPE_RE);
    expect(JSON.stringify(db.calls)).not.toContain(key);
    res = await handle(req({ action: 'deposit', device_id: D, key }), deps(db, env, logs));
    expect(await res.json()).toMatchObject({ ok: true, duplicate: true, version: 1 });
    res = await handle(req({ action: 'fetch', device_id: D }), deps(db, env, logs));
    expect(res.status).toBe(200);
    expect(res.headers.get('Cache-Control')).toBe('no-store');
    const body = await res.json();
    expect(body.keys[0]).toMatchObject({ version: 1, key, rewrap_due: false });
    expect(logs.join('')).not.toContain(key);
  });

  it('a version conflict is retried with the next version (bound into the wrap)', async () => {
    const env = { current: secret() };
    const db = fakeDb();
    const inner = db.rpc();
    let raced = false;
    db.rpc = () => async (fn, a) => {
      if (fn === 'till_key_deposit' && a.p_wrapped_key && !raced) {
        raced = true; // another till's deposit lands first
        db.rows.push({ version: 1, wrapped_key: a.p_wrapped_key, fp: 'x'.repeat(43), deposited_at: 'now' });
      }
      return inner(fn, a);
    };
    const key = b64encode(rnd(32));
    const res = await handle(req({ action: 'deposit', device_id: D, key }), deps(db, env));
    expect(await res.json()).toMatchObject({ ok: true, version: 2 });
    const keys = await loadWrapKeys(env);
    const back = await unwrapTillKey(keys, { tenantId: T, deviceId: D, version: 2, envelope: db.rows[1].wrapped_key });
    expect(b64encode(back)).toBe(key);
  });

  it('missing secret fails closed before the database is touched', async () => {
    const db = fakeDb();
    for (const action of ['deposit', 'fetch']) {
      const res = await handle(req({ action, device_id: D, key: b64encode(rnd(32)) }), deps(db, {}));
      expect(res.status).toBe(503);
      expect(await res.json()).toEqual({ ok: false, code: 'TILL_KEY_WRAP_KEY_MISSING' });
    }
    expect(db.calls).toHaveLength(0);
    expect(db.rows).toHaveLength(0);
  });

  it('refusals carry the database reason as a code; errors never echo the key', async () => {
    const env = { current: secret() };
    const db = fakeDb({ owner: false });
    let res = await handle(req({ action: 'fetch', device_id: D }), deps(db, env));
    expect(res.status).toBe(403);
    expect(await res.json()).toMatchObject({ ok: false, code: 'TILL_KEY_NOT_OWNER', reason: 'not_owner' });
    const shortKey = b64encode(rnd(8));
    res = await handle(req({ action: 'deposit', device_id: D, key: shortKey }), deps(db, env));
    expect(res.status).toBe(400);
    const txt = await res.text();
    expect(txt).not.toContain(shortKey);
    expect(JSON.parse(txt).code).toBe('TILL_KEY_BAD_KEY');
  });

  it('a stored envelope that does not open is reported per version, never as a key', async () => {
    const env = { current: secret() };
    const db = fakeDb();
    db.rows.push({ version: 1, wrapped_key: `tkw1.0a1b2c3d.${'n'.repeat(16)}.${'c'.repeat(64)}`, fp: 'f'.repeat(43), deposited_at: 'x' });
    const res = await handle(req({ action: 'fetch', device_id: D }), deps(db, env));
    const body = await res.json();
    expect(body.usable).toBe(0);
    expect(body.keys[0]).toEqual({ version: 1, kid: '0a1b2c3d', deposited_at: 'x', error: 'TILL_KEY_WRAP_KEY_UNKNOWN' });
  });

  it('auth and request shape', async () => {
    const env = { current: secret() };
    const db = fakeDb();
    expect((await handle(req({ action: 'fetch', device_id: D }, { auth: null }), deps(db, env))).status).toBe(401);
    expect((await handle(req({ action: 'fetch', device_id: D }), { ...deps(db, env), getUser: async () => false })).status).toBe(401);
    expect((await handle(req({ action: 'steal', device_id: D }), deps(db, env))).status).toBe(400);
    expect((await handle(req({ action: 'fetch', device_id: 'nope' }), deps(db, env))).status).toBe(400);
    expect((await handle(req('{bad json'), deps(db, env))).status).toBe(400);
    expect((await handle(req(null, { method: 'GET' }), deps(db, env))).status).toBe(405);
    const r = await handle(req({ action: 'revoke', device_id: D, version: 1 }), deps(db, {}));
    expect(r.status).toBe(200); // revoke holds no key material: works without the secret
  });
});
