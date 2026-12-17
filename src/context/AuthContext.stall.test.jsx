import React from 'react';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { installMiniDom } from '../test/miniDom.js';

/**
 * Opening the app while the server stalls.
 *
 *  - The users read answers with a gateway 504: "couldn't reach", and Try
 *    again re-reads in place (no reload).
 *  - The users read is REFUSED (401 / 42501): its own failure, not
 *    "couldn't reach" and not "not set up".
 *  - A stored sign-in whose token needs a refresh: getSession does not answer
 *    within 15 s. Not Login: sessionStalled, and the profile loads when the
 *    token refreshes later (TOKEN_REFRESHED).
 *  - A refused refresh (auth removed the stored session) still leads to Login.
 */

const sb = {
  getSession: null,
  listener: null,
  usersReads: [],
  users: async () => ({ data: null, error: null }),
};
vi.mock('../lib/supabase', () => ({
  supabase: {
    auth: {
      getSession: () => sb.getSession(),
      onAuthStateChange: (cb) => { sb.listener = cb; return { data: { subscription: { unsubscribe() {} } } }; },
      signOut: async () => ({ error: null }),
    },
    from: (table) => ({
      select: () => ({
        eq: () => ({
          maybeSingle: () => { sb.usersReads.push(table); return sb.users(); },
        }),
      }),
    }),
    channel: () => ({ on() { return this; }, subscribe() { return this; } }),
    removeChannel: () => {},
  },
}));
vi.mock('../lib/realtime', () => ({ realtimeEnabled: () => false }));
vi.mock('../lib/readStore', () => ({ clearReadStore: async () => {} }));
vi.mock('../lib/shellCache', () => ({ dropShell: () => {} }));
vi.mock('../lib/offline/outbox.js', () => ({ ownerKeyFor: () => 'k', setActiveOwner: () => {} }));
vi.mock('../lib/offline/mode.js', () => ({ localFirstEnabled: () => false, localFirstFor: () => false, isElectron: () => false }));

globalThis.React = React;

const PROFILE = { id: 'u1', tenant_id: 't1', roles: ['OWNER'], status: 'ACTIVE' };
const SESSION = { user: { id: 'u1', email: 'owner@example.test' }, access_token: 'a', refresh_token: 'r' };

let dom; let root; let act;
const seen = {};
async function mount() {
  ({ act } = await import('react'));
  const { createRoot } = await import('react-dom/client');
  const { AuthProvider, useAuth } = await import('./AuthContext.jsx');
  const Probe = () => { const v = useAuth(); React.useEffect(() => { seen.ctx = v; }); return null; };
  root = createRoot(dom.container);
  await act(async () => { root.render(<AuthProvider><Probe /></AuthProvider>); });
}
const flush = async (ms = 0) => { await act(async () => { await vi.advanceTimersByTimeAsync(ms); }); };

beforeEach(() => {
  vi.useFakeTimers();
  dom = installMiniDom();
  sb.usersReads = [];
  sb.listener = null;
  vi.spyOn(console, 'error').mockImplementation(() => {});
});
afterEach(async () => {
  await act(async () => root.unmount());
  dom.cleanup();
  vi.useRealTimers();
  vi.restoreAllMocks();
});

describe('AuthContext during a stall', () => {
  it('a 504 on the users read is a read failure (not "not set up"); Try again re-reads in place', async () => {
    sb.getSession = async () => ({ data: { session: SESSION }, error: null });
    sb.users = async () => ({ data: null, error: { message: 'upstream request timeout' } });
    await mount();
    await flush();
    expect(seen.ctx.currentUser).toBe(null);
    expect(seen.ctx.profileReadFailure).toEqual({ message: 'upstream request timeout' });
    expect(seen.ctx.loading).toBe(false);

    sb.users = async () => ({ data: PROFILE, error: null });
    await act(async () => { await seen.ctx.retrySignInCheck(); });
    await flush();
    expect(seen.ctx.currentUser?.id).toBe('u1');
    expect(seen.ctx.profileReadFailure).toBe(null);
  });

  it('a refused users read keeps its own error, and never becomes NO_PROFILE', async () => {
    sb.getSession = async () => ({ data: { session: SESSION }, error: null });
    const refusal = { code: '42501', message: 'permission denied for table users' };
    sb.users = async () => ({ data: null, error: refusal });
    await mount();
    await flush();
    expect(seen.ctx.currentUser).toBe(null);
    expect(seen.ctx.profileReadFailure).toBe(refusal);
  });

  it('a stored sign-in getSession cannot confirm in 15 s: stalled, not Login; loads when the token refreshes', async () => {
    window.localStorage.setItem('sm-auth-token', JSON.stringify(SESSION));
    sb.getSession = () => new Promise(() => {});
    sb.users = async () => ({ data: PROFILE, error: null });
    await mount();
    await flush(15001);
    expect(seen.ctx.loading).toBe(false);
    expect(seen.ctx.session).toBe(null);
    expect(seen.ctx.sessionStalled?.message).toMatch(/timed out/);
    expect(seen.ctx.currentUser).toBe(null);
    expect(sb.usersReads).toEqual([]);

    await act(async () => { await sb.listener('TOKEN_REFRESHED', SESSION); });
    await flush();
    expect(seen.ctx.sessionStalled).toBe(null);
    expect(seen.ctx.currentUser?.id).toBe('u1');
    expect(sb.usersReads).toEqual(['users']);

    // An ordinary refresh later reads nothing again.
    await act(async () => { await sb.listener('TOKEN_REFRESHED', SESSION); });
    await flush();
    expect(sb.usersReads).toEqual(['users']);
  });

  it('auth gave the refresh up as retryable and kept the session: also stalled', async () => {
    window.localStorage.setItem('sm-auth-token', JSON.stringify(SESSION));
    sb.getSession = async () => ({ data: { session: null }, error: Object.assign(new Error('upstream request timeout'), { name: 'AuthRetryableFetchError', status: 504 }) });
    await mount();
    await flush();
    expect(seen.ctx.sessionStalled?.name).toBe('AuthRetryableFetchError');
  });

  it('a refused refresh (stored session removed) still leads to Login', async () => {
    sb.getSession = async () => ({ data: { session: null }, error: Object.assign(new Error('Invalid Refresh Token'), { name: 'AuthApiError', status: 400 }) });
    await mount();
    await flush();
    expect(seen.ctx.sessionStalled).toBe(null);
    expect(seen.ctx.session).toBe(null);
    expect(seen.ctx.currentUser).toBe(null);
  });

  it('no stored sign-in and getSession times out: Login as before', async () => {
    sb.getSession = () => new Promise(() => {});
    await mount();
    await flush(15001);
    expect(seen.ctx.sessionStalled).toBe(null);
    expect(seen.ctx.loading).toBe(false);
  });

  it('SIGNED_IN does not hold the auth callback on a request (auth awaits it inside its lock)', async () => {
    sb.getSession = async () => ({ data: { session: null }, error: null });
    let release;
    sb.users = () => new Promise((r) => { release = () => r({ data: PROFILE, error: null }); });
    await mount();
    await flush();
    let returned = false;
    await act(async () => { await sb.listener('SIGNED_IN', SESSION); returned = true; });
    expect(returned).toBe(true);
    expect(sb.usersReads).toEqual([]);          // not even started inside the callback
    await flush();
    expect(sb.usersReads).toEqual(['users']);
    await act(async () => { release(); });
    await flush();
    expect(seen.ctx.currentUser?.id).toBe('u1');
  });
});

