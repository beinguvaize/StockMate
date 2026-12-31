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
  signOut: async () => ({ error: null }),
};
vi.mock('../lib/supabase', () => ({
  supabase: {
    auth: {
      getSession: () => sb.getSession(),
      onAuthStateChange: (cb) => { sb.listener = cb; return { data: { subscription: { unsubscribe() {} } } }; },
      signOut: () => sb.signOut(),
    },
    from: (table) => ({
      select: () => ({
        eq: () => ({
          maybeSingle: () => { if (table === 'users') sb.usersReads.push(table); return sb.users(); },
        }),
      }),
    }),
    channel: () => ({ on() { return this; }, subscribe() { return this; } }),
    removeChannel: () => {},
  },
}));
vi.mock('../lib/realtime', () => ({ realtimeEnabled: () => false }));
vi.mock('../lib/readStore', () => ({ clearReadStore: async () => {} }));
vi.mock('../lib/shellCache', () => ({ dropShell: () => {}, readShell: () => null }));
vi.mock('../lib/networkOnly', () => ({ networkOnly: (q) => q }));
vi.mock('../lib/offline/outbox.js', () => ({ ownerKeyFor: () => 'k', setActiveOwner: (...a) => sb.owners.push(a[0]) }));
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
  sb.owners = [];
  sb.signOut = async () => ({ error: null });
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

  it('a sign-out while the deferred profile read is in flight wins (login() refusing a stopped shop)', async () => {
    sb.getSession = async () => ({ data: { session: null }, error: null });
    let release;
    sb.users = () => new Promise((r) => { release = () => r({ data: PROFILE, error: null }); });
    await mount();
    await flush();
    await act(async () => { await sb.listener('SIGNED_IN', SESSION); });
    await flush();
    await act(async () => { await sb.listener('SIGNED_OUT', null); });
    await act(async () => { release(); });
    await flush();
    expect(seen.ctx.currentUser).toBe(null);
    expect(seen.ctx.session).toBe(null);
  });

  it('a user switch while the first read is in flight keeps the second user', async () => {
    sb.getSession = async () => ({ data: { session: null }, error: null });
    const pending = [];
    sb.users = () => new Promise((r) => { pending.push(r); });
    await mount();
    await flush();
    await act(async () => { await sb.listener('SIGNED_IN', SESSION); });
    await flush();
    const S2 = { ...SESSION, user: { id: 'u2', email: 'other@example.test' } };
    await act(async () => { await sb.listener('SIGNED_IN', S2); });
    await flush();
    await act(async () => { pending[1]({ data: { ...PROFILE, id: 'u2' }, error: null }); });
    await flush();
    await act(async () => { pending[0]({ data: PROFILE, error: null }); });
    await flush();
    expect(seen.ctx.currentUser?.id).toBe('u2');
  });

  it('a second SIGNED_IN for the same user (Google return) reads and prepares the shop once', async () => {
    sb.getSession = async () => ({ data: { session: null }, error: null });
    let release;
    sb.users = () => new Promise((r) => { release = () => r({ data: PROFILE, error: null }); });
    await mount();
    await flush();
    await act(async () => { await sb.listener('SIGNED_IN', SESSION); });
    await flush();
    await act(async () => { await sb.listener('SIGNED_IN', SESSION); });
    await flush();
    await act(async () => { release(); });
    await flush();
    await act(async () => { await sb.listener('SIGNED_IN', SESSION); });
    await flush();
    expect(sb.usersReads).toEqual(['users']);
    expect(sb.owners).toEqual(['k']);
    expect(seen.ctx.currentUser?.id).toBe('u1');
  });

  it('a sign-out that fails during a stall still removes the stored sign-in', async () => {
    window.localStorage.setItem('sm-auth-token', JSON.stringify(SESSION));
    window.localStorage.setItem('sm-auth-token-code-verifier', 'v');
    window.localStorage.setItem('other', 'kept');
    sb.getSession = async () => ({ data: { session: SESSION }, error: null });
    sb.users = async () => ({ data: PROFILE, error: null });
    sb.signOut = async () => ({ error: Object.assign(new Error('upstream request timeout'), { name: 'AuthRetryableFetchError', status: 504 }) });
    await mount();
    await flush();
    expect(seen.ctx.currentUser?.id).toBe('u1');
    await act(async () => { await seen.ctx.logout({ force: true }); });
    await flush();
    expect(window.localStorage.getItem('sm-auth-token')).toBe(null);
    expect(window.localStorage.getItem('sm-auth-token-code-verifier')).toBe(null);
    expect(window.localStorage.getItem('other')).toBe('kept');
    expect(seen.ctx.currentUser).toBe(null);
    expect(seen.ctx.session).toBe(null);
  });

  it('a sign-out that worked leaves storage to auth', async () => {
    window.localStorage.setItem('sm-auth-token', JSON.stringify(SESSION));
    sb.getSession = async () => ({ data: { session: SESSION }, error: null });
    sb.users = async () => ({ data: PROFILE, error: null });
    await mount();
    await flush();
    await act(async () => { await seen.ctx.logout({ force: true }); });
    expect(window.localStorage.getItem('sm-auth-token')).not.toBe(null);
  });

  it('no users row: answered once, a second SIGNED_IN does not read again', async () => {
    sb.getSession = async () => ({ data: { session: SESSION }, error: null });
    sb.users = async () => ({ data: null, error: null });
    await mount();
    await flush();
    expect(seen.ctx.currentUser?.status).toBe('NO_PROFILE');
    await act(async () => { await sb.listener('SIGNED_IN', SESSION); });
    await flush();
    expect(sb.usersReads).toEqual(['users']);
  });

  it('a removed account: answered once, a second SIGNED_IN does not read again', async () => {
    sb.getSession = async () => ({ data: { session: SESSION }, error: null });
    sb.users = async () => ({ data: { ...PROFILE, deleted_at: '2026-12-01T00:00:00Z' }, error: null });
    await mount();
    await flush();
    expect(seen.ctx.currentUser?.profileMissing).toBe(true);
    await act(async () => { await sb.listener('SIGNED_IN', SESSION); });
    await flush();
    expect(sb.usersReads).toEqual(['users']);
  });

  it('signing out keeps the bill payments without an answer: the next person at this computer must find them', async () => {
    sb.getSession = async () => ({ data: { session: SESSION }, error: null });
    sb.users = async () => ({ data: PROFILE, error: null });
    const { keepNote, notesOf } = await import('../lib/billPaymentNotes');
    for (const shop of ['t1', 't2']) keepNote(shop, { id: `p-${shop}`, line: 'b1', amount: 50, at: Date.now(), state: 'lost' });
    await mount();
    await flush();
    await act(async () => { await seen.ctx.logout({ force: true }); });
    expect(seen.ctx.currentUser).toBe(null);
    expect(notesOf('t1').map((n) => n.id)).toEqual(['p-t1']);
    expect(notesOf('t2').map((n) => n.id)).toEqual(['p-t2']);
  });

  it('signing out forgets the client payments in doubt on this device; a session that merely ended does not', async () => {
    sb.getSession = async () => ({ data: { session: SESSION }, error: null });
    sb.users = async () => ({ data: PROFILE, error: null });
    const { keepPending, pendingPayment } = await import('../lib/unsurePayments');
    const lost = { id: 'p1', amount: 500, method: 'CASH', date: '2026-12-01', error: new TypeError('Failed to fetch') };
    keepPending('t1', 'c1', lost);
    keepPending('t1', 'c2', lost);
    window.localStorage.setItem('other', 'kept');
    await mount();
    await flush();
    await act(async () => { await sb.listener('SIGNED_OUT', null); });
    expect(pendingPayment('t1', 'c1')?.id).toBe('p1');
    await act(async () => { await seen.ctx.logout({ force: true }); });
    expect(pendingPayment('t1', 'c1')).toBe(null);
    expect(pendingPayment('t1', 'c2')).toBe(null);
    expect(window.localStorage.getItem('other')).toBe('kept');
  });
});
