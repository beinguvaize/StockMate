import React from 'react';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { installMiniDom } from '../test/miniDom.js';

/**
 * A login the shop switched off or removed, together with main's rule that a
 * server which did not answer is never read as an answer about the account.
 */

const sb = {
  getSession: null,
  listener: null,
  usersReads: [],
  users: async () => ({ data: null, error: null }),
  signOut: async () => ({ error: null }),
  state: async () => ({ data: 'NONE', error: null }),
  asked: 0,
};
vi.mock('../lib/supabase', () => ({
  supabase: {
    rpc: (fn) => { if (fn === 'my_login_state') sb.asked += 1; return sb.state(); },
    auth: {
      getSession: () => sb.getSession(),
      onAuthStateChange: (cb) => { sb.listener = cb; return { data: { subscription: { unsubscribe() {} } } }; },
      signOut: () => sb.signOut(),
      signInWithPassword: async () => ({ data: {}, error: sb.refusal }),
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
  sb.asked = 0;
  sb.state = async () => ({ data: 'NONE', error: null });
  sb.users = async () => ({ data: null, error: null });
  sb.getSession = async () => ({ data: { session: SESSION }, error: null });
  sb.signOut = async () => ({ error: null });
  vi.spyOn(console, 'error').mockImplementation(() => {});
});
afterEach(async () => {
  await act(async () => root.unmount());
  dom.cleanup();
  vi.useRealTimers();
  vi.restoreAllMocks();
});

describe('a switched-off or removed login', () => {
  const NO_ANSWER = { message: 'upstream request timeout' };
  const signIn = async () => {
    sb.getSession = async () => ({ data: { session: null }, error: null });
    await mount();
    await flush();
    await act(async () => { await sb.listener('SIGNED_IN', SESSION); });
    await flush();
  };
  const open = async () => { await mount(); await flush(); };

  for (const [how, go] of [['opening the app', open], ['signing in', signIn]]) {
    it(`${how}: no row and the server says OFF`, async () => {
      sb.state = async () => ({ data: 'OFF', error: null });
      await go();
      expect(seen.ctx.currentUser).toMatchObject({ accountOff: true, profileMissing: true, roles: [] });
      expect(seen.ctx.profileReadFailure).toBe(null);
    });

    it(`${how}: no row and the server says REMOVED`, async () => {
      sb.state = async () => ({ data: 'REMOVED', error: null });
      await go();
      expect(seen.ctx.currentUser).toMatchObject({ accountRemoved: true, profileMissing: true, roles: [] });
    });

    it(`${how}: its own row is still readable and says INACTIVE: the same screen, nothing asked`, async () => {
      sb.users = async () => ({ data: { ...PROFILE, status: ' inactive ' }, error: null });
      await go();
      expect(seen.ctx.currentUser).toMatchObject({ accountOff: true, profileMissing: true, roles: [] });
      expect(sb.asked).toBe(0);
    });

    it(`${how}: the users read got no answer: a read failure, my_login_state is not asked`, async () => {
      sb.users = async () => ({ data: null, error: NO_ANSWER });
      sb.state = async () => ({ data: 'REMOVED', error: null });
      await go();
      expect(seen.ctx.currentUser).toBe(null);
      expect(seen.ctx.profileReadFailure).toBe(NO_ANSWER);
      expect(sb.asked).toBe(0);
    });

    it(`${how}: my_login_state got no answer: a read failure, never "removed" or "not set up"; Try again works`, async () => {
      sb.state = async () => ({ data: null, error: NO_ANSWER });
      await go();
      expect(seen.ctx.currentUser).toBe(null);
      expect(seen.ctx.profileReadFailure).toBe(NO_ANSWER);
      expect(seen.ctx.loading).toBe(false);

      sb.getSession = async () => ({ data: { session: SESSION }, error: null });
      sb.users = async () => ({ data: PROFILE, error: null });
      await act(async () => { await seen.ctx.retrySignInCheck(); });
      await flush();
      expect(seen.ctx.currentUser).toMatchObject({ id: 'u1', roles: ['OWNER'] });
      expect(seen.ctx.profileReadFailure).toBe(null);
    });

    it(`${how}: my_login_state never answers: a read failure after 15 s, not a hang`, async () => {
      sb.state = () => new Promise(() => {});
      await go();
      await flush(15001);
      expect(seen.ctx.loading).toBe(false);
      expect(seen.ctx.currentUser).toBe(null);
      expect(seen.ctx.profileReadFailure?.message).toMatch(/timed out/);
    });

    it(`${how}: an active login is not asked about and opens as before`, async () => {
      sb.users = async () => ({ data: PROFILE, error: null });
      await go();
      expect(seen.ctx.currentUser).toMatchObject({ id: 'u1', roles: ['OWNER'] });
      expect(sb.asked).toBe(0);
    });
  }

  it('login() passes the refusal code on, so Login can open the email code screen', async () => {
    sb.getSession = async () => ({ data: { session: null }, error: null });
    sb.refusal = { code: 'email_not_confirmed', status: 400, message: 'Email not confirmed' };
    await mount();
    await flush();
    const res = await seen.ctx.login('owner@example.test', 'x');
    expect(res).toEqual({ success: false, error: 'Email not confirmed', code: 'email_not_confirmed' });
  });

  it('opening the app: a server without my_login_state still says "not set up"', async () => {
    sb.state = async () => ({ data: null, error: { code: 'PGRST202', message: 'function not found' } });
    await open();
    expect(seen.ctx.currentUser).toMatchObject({ status: 'NO_PROFILE', profileMissing: true });
  });

  it('signed out while my_login_state was being asked: stays signed out', async () => {
    let answer;
    sb.state = () => new Promise((ok) => { answer = ok; });
    await signIn();
    await act(async () => { await sb.listener('SIGNED_OUT', null); });
    await act(async () => { answer({ data: 'OFF', error: null }); });
    await flush();
    expect(seen.ctx.currentUser).toBe(null);
  });
});
