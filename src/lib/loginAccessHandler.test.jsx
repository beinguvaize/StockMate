// login-access (edge function) handler and the web pieces around a switched-off
// login, with fakes. No network.
import React from 'react';
import { describe, it, expect, vi } from 'vitest';
import { renderToStaticMarkup } from 'react-dom/server';
import { handleLoginAccess, BAN_OFF, BAN_ON, OFF_LATER } from '../../supabase/functions/_shared/loginAccessHandler.ts';
import {
  OFF_WORDS, SESSION_LATER_WORDS, readLoginState, missingRowUser, isBannedError, signInErrorWords,
} from './loginState';
import { syncLoginAccess, SIGN_IN_LATER_WORDS } from './loginAccess';
import { describeOtpError } from './phoneAuth';
import AccountNotProvisioned from '../components/AccountNotProvisioned';

vi.mock('./supabase', () => ({ supabase: { functions: { invoke: () => { throw new Error('no network'); } } } }));
globalThis.React = React;

const post = (body, token = 'jwt-of-owner') => new Request('https://x/login-access', {
  method: 'POST',
  headers: { 'content-type': 'application/json', ...(token ? { Authorization: `Bearer ${token}` } : {}) },
  body: JSON.stringify(body),
});
const deps = (over = {}) => {
  const calls = { check: [], ban: [], log: [] };
  return {
    calls,
    checkAsCaller: async (jwt, id, state) => { calls.check.push([jwt, id, state]); return { data: { ok: true }, error: null }; },
    setBan: async (id, d) => { calls.ban.push([id, d]); return { error: null }; },
    log: (...a) => calls.log.push(a),
    ...over,
  };
};

describe('login-access handler', () => {
  it('off: checks as the caller, then bans for good', async () => {
    const d = deps();
    const r = await handleLoginAccess(post({ user_id: 'U2', state: 'off' }), d);
    expect(r.status).toBe(200);
    expect(await r.json()).toEqual({ ok: true, state: 'off' });
    expect(d.calls.check).toEqual([['jwt-of-owner', 'U2', 'off']]);
    expect(d.calls.ban).toEqual([['U2', BAN_OFF]]);
    expect(BAN_OFF).toBe('876000h');
  });
  it('on: lifts the ban', async () => {
    const d = deps();
    await handleLoginAccess(post({ user_id: 'U2', state: 'on' }), d);
    expect(d.calls.ban).toEqual([['U2', BAN_ON]]);
    expect(BAN_ON).toBe('none');
  });
  it('no token, bad body: refused before any check or ban', async () => {
    const d = deps();
    expect((await handleLoginAccess(post({ user_id: 'U2', state: 'off' }, ''), d)).status).toBe(401);
    expect((await handleLoginAccess(post({ user_id: 'U2', state: 'maybe' }), d)).status).toBe(400);
    expect((await handleLoginAccess(post({ state: 'off' }), d)).status).toBe(400);
    expect(d.calls.check).toEqual([]);
    expect(d.calls.ban).toEqual([]);
  });
  it('a refusal from the check: its words and status, no ban', async () => {
    for (const [hint, status] of [['forbidden', 403], ['not_found', 404], ['conflict', 409], ['not_signed_in', 401]]) {
      const d = deps({ checkAsCaller: async () => ({ data: null, error: { message: 'LOGIN_ACCESS: The shop must keep one owner who can sign in.', hint } }) });
      const r = await handleLoginAccess(post({ user_id: 'U2', state: 'off' }), d);
      expect(r.status).toBe(status);
      expect((await r.json()).message).toBe('The shop must keep one owner who can sign in.');
      expect(d.calls.ban).toEqual([]);
    }
  });
  it('a failed ban is logged and answered in plain words, never swallowed', async () => {
    const d = deps({ setBan: async () => ({ error: { message: 'admin api down' } }) });
    const r = await handleLoginAccess(post({ user_id: 'U2', state: 'off' }), d);
    expect(r.status).toBe(502);
    expect((await r.json()).message).toBe(OFF_LATER);
    expect(d.calls.log.length).toBe(1);
  });
  it('an unexpected check error is logged, 500, no ban', async () => {
    const d = deps({ checkAsCaller: async () => ({ data: null, error: { message: 'boom' } }) });
    const r = await handleLoginAccess(post({ user_id: 'U2', state: 'off' }), d);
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
    expect(renderToStaticMarkup(<AccountNotProvisioned email="a@b.c" onSignOut={() => {}} />)).toContain('This account is not set up yet');
  });
  it("Supabase's banned error at sign-in reads as the off words (password and WhatsApp code)", () => {
    expect(isBannedError({ code: 'user_banned', message: 'User is banned' })).toBe(true);
    expect(isBannedError({ message: 'User is banned' })).toBe(true);
    expect(isBannedError({ message: 'Invalid login credentials' })).toBe(false);
    expect(signInErrorWords({ code: 'user_banned', message: 'User is banned' })).toBe(OFF_WORDS);
    expect(signInErrorWords({ message: 'Invalid login credentials' })).toBe('Invalid login credentials');
    expect(describeOtpError({ message: 'User is banned', status: 400 })).toMatchObject({ code: 'LOGIN_OFF', message: OFF_WORDS });
  });
  it('syncLoginAccess: null when done; the later words when it fails, logged', async () => {
    expect(await syncLoginAccess('U2', false, async () => ({ data: { ok: true }, error: null }))).toBeNull();
    const err = vi.spyOn(console, 'error').mockImplementation(() => {});
    expect(await syncLoginAccess('U2', false, async () => ({ data: null, error: { message: 'x', context: { json: async () => ({ message: 'm' }) } } }))).toBe(SESSION_LATER_WORDS);
    expect(await syncLoginAccess('U2', true, async () => { throw new Error('offline'); })).toBe(SIGN_IN_LATER_WORDS);
    expect(err).toHaveBeenCalledTimes(2);
    err.mockRestore();
  });
});
