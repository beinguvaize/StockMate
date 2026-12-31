import { readFileSync } from 'fs';
import { join } from 'path';
// login-access (edge function) handler and the web pieces around a switched-off
// login, with fakes. No network.
import React from 'react';
import { describe, it, expect, vi } from 'vitest';
import { renderToStaticMarkup } from 'react-dom/server';
import { handleLoginAccess, applyLoginState, isNoLoginError, BAN_OFF, BAN_ON, OFF_LATER, BANNED_BY_SHOP } from '../../supabase/functions/_shared/loginAccessHandler.ts';
import {
  OFF_WORDS, REMOVED_WORDS, BANNED_WORDS, SESSION_LATER_WORDS, readLoginState, missingRowUser, isBannedError, signInErrorWords,
} from './loginState';
import { syncLoginAccess, SIGN_IN_LATER_WORDS, pendingUnbans, markUnban, allowSignIn, syncAllLogins } from './loginAccess';
import { describeOtpError } from './phoneAuth';
import AccountNotProvisioned from '../components/AccountNotProvisioned';

vi.mock('./supabase', () => ({ supabase: { functions: { invoke: () => { throw new Error('no network'); } } } }));
globalThis.React = React;

const post = (body, token = 'jwt-of-owner') => new Request('https://x/login-access', {
  method: 'POST',
  headers: { 'content-type': 'application/json', ...(token ? { Authorization: `Bearer ${token}` } : {}) },
  body: JSON.stringify(body),
});
const U2 = '00000000-0000-4000-8000-000000000002';
const ON1 = '00000000-0000-4000-8000-000000000001';
const OFF1 = '00000000-0000-4000-8000-000000000003';
const P = '00000000-0000-4000-8000-000000000004';
const X = '00000000-0000-4000-8000-000000000005';
const NOAUTH = '00000000-0000-4000-8000-000000000006';
// auth: user id -> { banned, bannedBy } as the admin API would answer
const deps = (over = {}, auth = {}) => {
  const calls = { check: [], ban: [], log: [], list: [] };
  return {
    calls,
    checkAsCaller: async (jwt, id, state) => { calls.check.push([jwt, id, state]); return { data: { ok: true }, error: null }; },
    listAsCaller: async (jwt) => { calls.list.push(jwt); return { data: [], error: null }; },
    readAuth: async (id) => ({ data: id in auth ? auth[id] : { banned: false, bannedBy: null }, error: null }),
    setBan: async (id, d, by) => { calls.ban.push([id, d, by]); return { error: null }; },
    log: (...a) => calls.log.push(a),
    ...over,
  };
};

describe('login-access handler', () => {
  it('off: checks as the caller, then bans for good', async () => {
    const d = deps();
    const r = await handleLoginAccess(post({ user_id: U2, state: 'off' }), d);
    expect(r.status).toBe(200);
    expect(await r.json()).toEqual({ ok: true, state: 'off' });
    expect(d.calls.check).toEqual([['jwt-of-owner', U2, 'off']]);
    expect(d.calls.ban).toEqual([[U2, BAN_OFF, BANNED_BY_SHOP]]);
    expect(BAN_OFF).toBe('876000h');
  });
  it('on: lifts the ban the shop set, and clears the marker', async () => {
    const d = deps({}, { [U2]: { banned: true, bannedBy: 'shop' } });
    await handleLoginAccess(post({ user_id: U2, state: 'on' }), d);
    expect(d.calls.ban).toEqual([[U2, BAN_ON, null]]);
    expect(BAN_ON).toBe('none');
  });
  it('on never lifts a ban the shop did not set (platform ban stands)', async () => {
    const d = deps({}, { [U2]: { banned: true, bannedBy: null } });
    const r = await handleLoginAccess(post({ user_id: U2, state: 'on' }), d);
    expect(r.status).toBe(200);
    expect(d.calls.ban).toEqual([]);
  });
  it("off on a login someone else banned leaves it, and does not mark it as the shop's", async () => {
    const d = deps({}, { [U2]: { banned: true, bannedBy: 'platform' } });
    await handleLoginAccess(post({ user_id: U2, state: 'off' }), d);
    expect(d.calls.ban).toEqual([]);
  });
  it('applyLoginState is idempotent', async () => {
    const d = deps({}, { [ON1]: { banned: true, bannedBy: 'shop' }, [OFF1]: { banned: false, bannedBy: null } });
    expect(await applyLoginState(d, ON1, 'off')).toEqual({ error: null, changed: false });
    expect(await applyLoginState(d, OFF1, 'on')).toEqual({ error: null, changed: false });
    expect(d.calls.ban).toEqual([]);
  });
  it('sync: every login the caller may change follows its users row', async () => {
    const d = deps({
      listAsCaller: async () => ({ data: [{ user_id: ON1, state: 'on' }, { user_id: OFF1, state: 'off' }, { user_id: P, state: 'on' }, { bad: 1 }], error: null }),
    }, { [ON1]: { banned: true, bannedBy: 'shop' }, [OFF1]: { banned: false, bannedBy: null }, [P]: { banned: true, bannedBy: null } });
    const r = await handleLoginAccess(post({ action: 'sync' }), d);
    expect(r.status).toBe(200);
    expect(await r.json()).toEqual({ ok: true, synced: 3, changed: 2, failed: [], no_login: [] });
    expect(d.calls.ban).toEqual([[ON1, BAN_ON, null], [OFF1, BAN_OFF, BANNED_BY_SHOP]]);
  });
  it('sync: a refused list keeps its words; a failed login is named and logged', async () => {
    const no = deps({ listAsCaller: async () => ({ data: null, error: { message: 'LOGIN_ACCESS: Your login cannot manage logins in this shop.', hint: 'forbidden' } }) });
    const r1 = await handleLoginAccess(post({ action: 'sync' }), no);
    expect(r1.status).toBe(403);
    const d = deps({ listAsCaller: async () => ({ data: [{ user_id: X, state: 'on' }], error: null }), setBan: async () => ({ error: { message: 'down' } }) },
      { [X]: { banned: true, bannedBy: 'shop' } });
    const r2 = await handleLoginAccess(post({ action: 'sync' }), d);
    expect(r2.status).toBe(502);
    expect((await r2.json()).failed).toEqual([X]);
    expect(d.calls.log.length).toBe(1);
  });
  it('sync: a users row with no sign-in login is skipped, not a failure (200, no ban)', async () => {
    const d = deps({ listAsCaller: async () => ({ data: [{ user_id: NOAUTH, state: 'on' }, { user_id: U2, state: 'off' }], error: null }) },
      { [NOAUTH]: null });
    const r = await handleLoginAccess(post({ action: 'sync' }), d);
    expect(r.status).toBe(200);
    const b = await r.json();
    expect(b).toMatchObject({ ok: true, synced: 2, failed: [], no_login: [NOAUTH] });
    expect(d.calls.ban).toEqual([[U2, BAN_OFF, BANNED_BY_SHOP]]);
  });
  it('switching a login with no sign-in side answers ok, nothing to ban', async () => {
    const d = deps({}, { [NOAUTH]: null });
    const r = await handleLoginAccess(post({ user_id: NOAUTH, state: 'off' }), d);
    expect(r.status).toBe(200);
    expect(d.calls.ban).toEqual([]);
  });
  it('isNoLoginError: only GoTrue user_not_found with status 404', () => {
    expect(isNoLoginError({ code: 'user_not_found', status: 404, message: 'User not found' })).toBe(true);
    expect(isNoLoginError({ status: 404, message: 'User not found' })).toBe(false);
    expect(isNoLoginError({ code: 'user_not_found', status: 500 })).toBe(false);
    expect(isNoLoginError({ code: 'unexpected_failure', status: 404, message: 'not found' })).toBe(false);
    expect(isNoLoginError(null)).toBe(false);
  });
  it('sync: a generic 404 from the admin API stays a failure (502, named), so the marker is kept', async () => {
    const d = deps({ listAsCaller: async () => ({ data: [{ user_id: U2, state: 'on' }], error: null }),
      readAuth: async () => ({ data: null, error: { message: 'Not Found' } }) });
    const r = await handleLoginAccess(post({ action: 'sync' }), d);
    expect(r.status).toBe(502);
    expect((await r.json()).failed).toEqual([U2]);
  });
  it('sync: a users.id that is not a uuid is skipped as no_login without asking the admin API', async () => {
    const seen = [];
    const d = deps({ listAsCaller: async () => ({ data: [{ user_id: 'legacy-7', state: 'off' }], error: null }),
      readAuth: async (id) => { seen.push(id); return { data: { banned: false, bannedBy: null }, error: null }; } });
    const r = await handleLoginAccess(post({ action: 'sync' }), d);
    expect(r.status).toBe(200);
    expect((await r.json()).no_login).toEqual(['legacy-7']);
    expect(seen).toEqual([]);
    expect(d.calls.ban).toEqual([]);
  });
  it('the edge function maps only isNoLoginError to no login; an empty answer is an error', () => {
    const src = readFileSync(join(process.cwd(), 'supabase', 'functions', 'login-access', 'index.ts'), 'utf8');
    expect(src).toContain('if (isNoLoginError(error)) return { data: null, error: null };');
    expect(src).not.toMatch(/\/not found\/i/);
    expect(src).toContain('if (!data?.user) return { data: null, error: { message:');
  });
  it('no token, bad body: refused before any check or ban', async () => {
    const d = deps();
    expect((await handleLoginAccess(post({ user_id: U2, state: 'off' }, ''), d)).status).toBe(401);
    expect((await handleLoginAccess(post({ user_id: U2, state: 'maybe' }), d)).status).toBe(400);
    expect((await handleLoginAccess(post({ state: 'off' }), d)).status).toBe(400);
    expect(d.calls.check).toEqual([]);
    expect(d.calls.ban).toEqual([]);
  });
  it('a refusal from the check: its words and status, no ban', async () => {
    for (const [hint, status] of [['forbidden', 403], ['not_found', 404], ['conflict', 409], ['not_signed_in', 401]]) {
      const d = deps({ checkAsCaller: async () => ({ data: null, error: { message: 'LOGIN_ACCESS: The shop must keep one owner who can sign in.', hint } }) });
      const r = await handleLoginAccess(post({ user_id: U2, state: 'off' }), d);
      expect(r.status).toBe(status);
      expect((await r.json()).message).toBe('The shop must keep one owner who can sign in.');
      expect(d.calls.ban).toEqual([]);
    }
  });
  it('a failed ban is logged and answered in plain words, never swallowed', async () => {
    const d = deps({ setBan: async () => ({ error: { message: 'admin api down' } }) });
    const r = await handleLoginAccess(post({ user_id: U2, state: 'off' }), d);
    expect(r.status).toBe(502);
    expect((await r.json()).message).toBe(OFF_LATER);
    expect(d.calls.log.length).toBe(1);
  });
  it('an unexpected check error is logged, 500, no ban', async () => {
    const d = deps({ checkAsCaller: async () => ({ data: null, error: { message: 'boom' } }) });
    const r = await handleLoginAccess(post({ user_id: U2, state: 'off' }), d);
    expect(r.status).toBe(500);
    expect(d.calls.ban).toEqual([]);
    expect(d.calls.log.length).toBe(1);
  });
});

describe('switched-off login on the web', () => {
  it('my_login_state: only the four answers; a failure is NONE', async () => {
    expect(await readLoginState(async () => ({ data: 'OFF', error: null }))).toBe('OFF');
    expect(await readLoginState(async () => ({ data: 'REMOVED', error: null }))).toBe('REMOVED');
    expect(await readLoginState(async () => ({ data: 'weird', error: null }))).toBe('NONE');
    const err = vi.spyOn(console, 'error').mockImplementation(() => {});
    expect(await readLoginState(async () => ({ data: null, error: { message: 'x' } }))).toBe('NONE');
    expect(await readLoginState(async () => { throw new Error('offline'); })).toBe('NONE');
    err.mockRestore();
  });
  it('maps the state to the blocked screen', () => {
    const s = { id: 'U', email: 'a@b.c' };
    expect(missingRowUser(s, 'OFF')).toMatchObject({ accountOff: true, profileMissing: true, roles: [] });
    expect(missingRowUser(s, 'REMOVED')).toMatchObject({ accountRemoved: true });
    expect(missingRowUser(s, 'NONE')).toMatchObject({ status: 'NO_PROFILE' });
    expect(missingRowUser(s, 'NONE').accountOff).toBeUndefined();
  });
  it('the off screen says so, with Sign out; removed and not-set-up keep their words', () => {
    const off = renderToStaticMarkup(<AccountNotProvisioned email="a@b.c" onSignOut={() => {}} off />);
    expect(off).toContain('This login is switched off');
    expect(off).toContain(OFF_WORDS);
    expect(off).toContain('Sign out');
    expect(renderToStaticMarkup(<AccountNotProvisioned email="a@b.c" onSignOut={() => {}} removed />)).toContain('This account no longer has access');
    // The address still has a sign-in login, so it cannot be added again.
    expect(REMOVED_WORDS).toMatch(/another email address/);
    expect(BANNED_WORDS).toMatch(/switched off or removed/);
    expect(renderToStaticMarkup(<AccountNotProvisioned email="a@b.c" onSignOut={() => {}} removed />)).not.toMatch(/add this address again/);
    expect(renderToStaticMarkup(<AccountNotProvisioned email="a@b.c" onSignOut={() => {}} />)).toContain('This account is not set up yet');
  });
  it("Supabase's banned error at sign-in reads as the off words (password and WhatsApp code)", () => {
    expect(isBannedError({ code: 'user_banned', message: 'User is banned' })).toBe(true);
    expect(isBannedError({ message: 'User is banned' })).toBe(true);
    expect(isBannedError({ message: 'Invalid login credentials' })).toBe(false);
    expect(signInErrorWords({ code: 'user_banned', message: 'User is banned' })).toBe(BANNED_WORDS);
    expect(signInErrorWords({ message: 'Invalid login credentials' })).toBe('Invalid login credentials');
    expect(describeOtpError({ message: 'User is banned', status: 400 })).toMatchObject({ code: 'LOGIN_OFF', message: BANNED_WORDS });
  });
  it('syncLoginAccess: null when done; the later words when it fails, logged', async () => {
    expect(await syncLoginAccess(U2, false, async () => ({ data: { ok: true }, error: null }))).toBeNull();
    const err = vi.spyOn(console, 'error').mockImplementation(() => {});
    expect(await syncLoginAccess(U2, false, async () => ({ data: null, error: { message: 'x', context: { json: async () => ({ message: 'm' }) } } }))).toBe(SESSION_LATER_WORDS);
    expect(await syncLoginAccess(U2, true, async () => { throw new Error('offline'); })).toBe(SIGN_IN_LATER_WORDS);
    expect(err).toHaveBeenCalledTimes(2);
    err.mockRestore();
  });
});

describe('a switch-on that did not reach sign-in: retry marker and sync', () => {
  const mem = () => { const m = new Map(); return { getItem: (k) => m.get(k) ?? null, setItem: (k, v) => m.set(k, v), removeItem: (k) => m.delete(k) }; };
  it('a failed allow is remembered per shop; a good one clears it', async () => {
    const store = mem();
    const err = vi.spyOn(console, 'error').mockImplementation(() => {});
    expect(await allowSignIn('T1', 'U2', async () => ({ data: null, error: { message: 'down' } }), store)).toBe(SIGN_IN_LATER_WORDS);
    expect(pendingUnbans('T1', store)).toEqual(['U2']);
    expect(pendingUnbans('T2', store)).toEqual([]);
    expect(await allowSignIn('T1', 'U2', async () => ({ data: { ok: true }, error: null }), store)).toBeNull();
    expect(pendingUnbans('T1', store)).toEqual([]);
    err.mockRestore();
  });
  it('markUnban ignores empty ids; a broken store reads as empty', () => {
    const store = mem();
    markUnban('T1', '', true, store);
    expect(pendingUnbans('T1', store)).toEqual([]);
    expect(pendingUnbans('T1', { getItem: () => '{bad' })).toEqual([]);
  });
  it('syncAllLogins asks for the sync action; false on any failure, logged', async () => {
    const seen = [];
    expect(await syncAllLogins(async (fn, o) => { seen.push([fn, o.body]); return { data: { ok: true }, error: null }; })).toBe(true);
    expect(seen).toEqual([['login-access', { action: 'sync' }]]);
    const err = vi.spyOn(console, 'error').mockImplementation(() => {});
    expect(await syncAllLogins(async () => ({ data: { ok: false, failed: ['X'] }, error: null }))).toBe(false);
    expect(await syncAllLogins(async () => { throw new Error('offline'); })).toBe(false);
    expect(err).toHaveBeenCalledTimes(2);
    err.mockRestore();
  });
});
