import React from 'react';
import 'fake-indexeddb/auto';
import { describe, it, expect, vi, beforeAll, beforeEach, afterEach } from 'vitest';
import { installMiniDom } from '../test/miniDom.js';

/**
 * The app, closed and opened again while the server cannot be reached: on the
 * desktop, and in a browser, where the service worker (a stand-in here, the same
 * rule as pwaCaching.js) keeps server reads and answers with them.
 *
 * Real pieces: AuthProvider, TenantProvider, useSales, the supabase client,
 * the local database and the send queue. Only `fetch` is a stand-in, so what
 * the client does with a dead connection is its own behaviour (it hands it
 * back as a value; it does not throw).
 */
vi.mock('../lib/realtime', () => ({ realtimeEnabled: () => false, default: () => false, LIVE_SURFACES: [] }));
vi.mock('./NotificationContext', () => ({ useNotifications: () => ({ addNotification: () => {}, notifications: [] }) }));
vi.setConfig({ testTimeout: 60_000, hookTimeout: 60_000 });

globalThis.React = React;
// Code the app loads on demand comes in real time, whatever the test clock says.
const realTimeout = globalThis.setTimeout;
const DAY = 86400000;
const START = new Date('2026-11-29T12:00:00+05:30').getTime();

const A = { id: 'u-a', email: 'a@example.test' };
const B = { id: 'u-b', email: 'b@example.test' };
const TOKEN = 'sm-auth-token';

let srv; let dom; let app; let cap;
let browser = false;
/** The service worker's saved answers. */
let kept;
/** What waits for the window to close (the stand-in DOM fires no events). */
const pagehide = new Set();

const json = (body, status = 200) => new Response(body === undefined ? null : JSON.stringify(body), { status, headers: { 'Content-Type': 'application/json' } });
const session = (user) => ({
  access_token: `t-${user.id}-${srv.tokens += 1}`, refresh_token: `r-${user.id}`, token_type: 'bearer', expires_in: 3600,
  expires_at: Math.floor(Date.now() / 1000) + srv.life, user: { ...user, aud: 'authenticated' },
});

const ownRow = (url) => url.pathname === '/rest/v1/users' && url.searchParams.get('id') === `eq.${A.id}`;

/** How the outside world behaves. Every way there is no answer from our server. */
const NET = {
  up: null,
  off: () => { throw new TypeError('Failed to fetch'); },
  down: async () => new Response('upstream request timeout', { status: 504 }),
  portal: async () => new Response('<html><body>Sign in to this Wi-Fi</body></html>', { status: 200, headers: { 'Content-Type': 'text/html' } }),
  // Up, but a sign-in renewal gets its answer only when the test lets it.
  held: async (init, url) => { if (url.pathname === '/auth/v1/token') await new Promise((r) => { srv.release = r; }); return serve(url, init, true); },
  // Every answer comes, but only after `srv.delay` (a line that stays slow).
  late: async (init, url) => { if (ownRow(url)) srv.userReads.push(Date.now()); await new Promise((r) => { setTimeout(r, srv.delay); }); return serve(url, init, true); },
  // Our server is up, but the person's row never comes.
  // No internet, and the shop's own read ends late.
  shopLate: (init, url) => (url.pathname === '/rest/v1/tenants' ? NET.slow(init) : NET.off()),
  hangs: (init, url) => { if (!ownRow(url)) return serve(url, init, true); srv.userReads.push(Date.now()); return NET.slow(init); },
  slow: (init) => new Promise((_, reject) => { init?.signal?.addEventListener('abort', () => reject(init.signal.reason)); }),
};

async function serve(input, init = {}, answer = false) {
  const url = new URL(typeof input === 'string' ? input : input.url || input);
  if (NET[srv.net] && !answer) return NET[srv.net](init, url);
  const path = url.pathname;
  const who = String(new Headers(init.headers).get('authorization') || '').replace('Bearer ', '');
  const uid = Object.keys(srv.users).find((id) => who.startsWith(`t-${id}-`)) || null;
  if (path === '/auth/v1/health') return json({});
  if (path === '/auth/v1/token') {
    const { refresh_token: rt } = JSON.parse(init.body);
    const user = [A, B].find((u) => `r-${u.id}` === rt);
    srv.renewals += 1;
    // Not before the app is on screen: here the files load one by one, in a build at once.
    if (srv.renewalError) await new Promise((r) => { setTimeout(r, 100); });
    if (srv.renewalError) return json({ code: srv.renewalError === 429 ? 'over_request_rate_limit' : 'unexpected_failure', msg: 'Not now' }, srv.renewalError);
    if (srv.refuseRefresh) return json({ code: 'refresh_token_not_found', error_code: 'refresh_token_not_found', msg: 'Invalid Refresh Token' }, 400);
    return json(session(user));
  }
  if (path === '/auth/v1/logout') { srv.logouts = (srv.logouts || 0) + 1; return new Response(null, { status: 204 }); }
  if (path === '/rest/v1/users') {
    if (srv.usersRefusal) return json(srv.usersRefusal, 403);
    const row = srv.users[uid];
    return json(row && url.searchParams.get('id') === `eq.${uid}` ? [row] : []);
  }
  if (path === '/rest/v1/tenants') {
    const id = String(url.searchParams.get('id')).replace('eq.', '');
    return json(srv.users[uid]?.tenant_id === id && srv.tenants[id] ? [srv.tenants[id]] : []);
  }
  if (path === '/rest/v1/rpc/my_login_state') return json(srv.loginState);
  if (path === '/rest/v1/rpc/process_sale') { srv.sales.push({ as: uid, ...JSON.parse(init.body) }); return json({ success: true }); }
  if (init.method && init.method !== 'GET') return json({});
  if (srv.rows && ['clients', 'products'].includes(path.split('/').pop())) {
    if (uid === A.id) await srv.rows;
    return json([{ id: `${uid}-row`, name: 'Row', tenant_id: srv.users[uid]?.tenant_id }]);
  }
  return json([]);
}

/** What the page's request meets: in a browser, the service worker first. */
async function fromPage(input, init = {}) {
  const url = new URL(typeof input === 'string' ? input : input.url || input);
  const saves = browser && (init.method || 'GET') === 'GET' && url.pathname.startsWith('/rest/')
    && new Headers(init.headers).get('x-client-info') !== 'bookledger-network-only';
  if (!saves) return serve(input, init);
  try {
    const res = await Promise.race([serve(input, init), new Promise((_, no) => { setTimeout(() => no(new Error('slow')), 4000); })]);
    if (res.status === 200) kept.set(url.href, await res.clone().text());
    return res;
  } catch (err) {
    if (!kept.has(url.href)) throw err;
    return new Response(kept.get(url.href), { status: 200, headers: { 'Content-Type': 'application/json' } });
  }
}

const pump = async (ms) => {
  for (let left = ms; left >= 0; left -= 500) {
    await app.act(async () => {
      await vi.advanceTimersByTimeAsync(Math.min(500, Math.max(left, 0)));
      for (let i = 0; i < 12; i += 1) await new Promise((r) => globalThis.setImmediate(r));
      await new Promise((r) => realTimeout(r, 2));
    });
  }
};

/** Start the app on this computer: fresh modules, same storage. */
async function start(ms = 3000) {
  vi.resetModules();
  const R = await import('react');
  const { createRoot } = await import('react-dom/client');
  const { AuthProvider, useAuth } = await import('./AuthContext.jsx');
  const { TenantProvider, useTenant } = await import('./TenantContext.jsx');
  const { useSales } = await import('../hooks/useSales.js');
  const outbox = await import('../lib/offline/outbox.js');
  // What sign-in loads on demand, loaded now: on a busy machine that took
  // longer than the test clock allows for.
  await Promise.all([
    import('../lib/offlineOpen.js'), import('../lib/offline/authGuard.js'), import('../lib/offline/mode.js'),
    import('../lib/offline/cache.js'), import('../lib/offline/shopSwitch.js'), import('../lib/offline/syncEngine.js'),
  ]);
  cap = {};
  const Probe = () => {
    const auth = useAuth(); const shop = useTenant();
    cap.auth = auth; cap.shop = shop;
    return shop.currentTenantId ? R.createElement(Till) : null;
  };
  const Till = () => { const { currentTenantId } = useTenant(); cap.sales = useSales(currentTenantId); return null; };
  const root = createRoot(dom.container);
  app = { act: R.act, root, outbox };
  await R.act(async () => { root.render(R.createElement(AuthProvider, null, R.createElement(TenantProvider, null, R.createElement(Probe)))); });
  await pump(ms);
}
async function close() {
  if (!app) return;
  const { supabase } = await import('../lib/supabase');
  await supabase.auth.stopAutoRefresh();
  await app.act(async () => app.root.unmount());
  app = null;
}
const storeSession = (user) => localStorage.setItem(TOKEN, JSON.stringify(session(user)));
const expireToken = () => {
  const s = JSON.parse(localStorage.getItem(TOKEN));
  localStorage.setItem(TOKEN, JSON.stringify({ ...s, expires_at: Math.floor(Date.now() / 1000) - 60 }));
};
/** A good day: opened with internet, then closed. */
async function usedOnline(user = A) { storeSession(user); await start(); await close(); }
const bill = async (id) => {
  let res;
  await app.act(async () => {
    const p = cap.sales.placeSale({ id, clientId: 'WALKIN', items: [{ productId: 'P1', name: 'Item', quantity: 1, price: 10 }], totalAmount: 10, status: 'COMPLETED' });
    for (let i = 0; i < 40; i += 1) { await vi.advanceTimersByTimeAsync(50); await new Promise((r) => globalThis.setImmediate(r)); }
    res = await p;
  });
  return res;
};
const isOpen = () => !!cap.auth.currentUser && !cap.auth.currentUser.profileMissing && !!cap.shop.currentTenantId;

beforeEach(() => {
  vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout', 'setInterval', 'clearInterval', 'Date'], now: START });
  dom = installMiniDom();
  pagehide.clear();
  const { addEventListener: add, removeEventListener: remove } = window;
  window.addEventListener = (t, f, ...o) => { if (t === 'pagehide') pagehide.add(f); return add?.call(window, t, f, ...o); };
  window.removeEventListener = (t, f, ...o) => { if (t === 'pagehide') pagehide.delete(f); return remove?.call(window, t, f, ...o); };
  Object.defineProperty(globalThis, 'navigator', { value: { userAgent: browser ? 'Mozilla/5.0 Chrome/140' : 'Electron/30.0', ...(browser && { serviceWorker: { controller: {} } }), platform: 'node', onLine: true, language: 'en' }, configurable: true, writable: true });
  vi.stubEnv('VITE_SUPABASE_URL', 'https://fake.supabase.co');
  vi.stubEnv('VITE_SUPABASE_ANON_KEY', 'anon');
  srv = {
    net: 'up', tokens: 0, life: 3600, delay: 6000, userReads: [], renewals: 0, renewalError: 0, refuseRefresh: false, usersRefusal: null, loginState: 'NONE', sales: [],
    users: {
      [A.id]: { id: A.id, email: A.email, name: 'A', tenant_id: 'shop-a', roles: ['SALES'], status: 'ACTIVE' },
      [B.id]: { id: B.id, email: B.email, name: 'B', tenant_id: 'shop-b', roles: ['OWNER'], status: 'ACTIVE' },
    },
    tenants: {
      'shop-a': { id: 'shop-a', name: 'Shop A', plan: 'GROWTH', status: 'ACTIVE' },
      'shop-b': { id: 'shop-b', name: 'Shop B', plan: 'PRO', status: 'ACTIVE' },
    },
  };
  globalThis.fetch = (input, init) => Promise.resolve().then(() => fromPage(input, init));
  kept = new Map();
  globalThis.caches = { delete: async (name) => { if (name === 'supabase-rest') kept.clear(); return true; } };
  for (const m of ['error', 'warn', 'info']) vi.spyOn(console, m).mockImplementation(() => {});
});
afterEach(async () => {
  await close();
  dom.cleanup();
  delete globalThis.caches;
  await new Promise((resolve) => { const r = indexedDB.deleteDatabase('stockmate-offline'); r.onsuccess = resolve; r.onerror = resolve; r.onblocked = resolve; });
  globalThis.indexedDB = new (await import('fake-indexeddb')).IDBFactory();
  vi.useRealTimers(); vi.unstubAllEnvs(); vi.restoreAllMocks();
});

describe.each([['desktop', false], ['browser', true]])('%s', (_kind, inBrowser) => {
beforeAll(() => { browser = inBrowser; });

describe('opening again with no answer from the server', () => {
  for (const [net, what] of [['off', 'no internet'], ['down', 'server unreachable'], ['portal', 'router up, no internet'], ['slow', 'very slow answer']]) {
    it(`${what}: opens the own shop, and a bill is kept and sent once later`, async () => {
      await usedOnline();
      srv.net = net;
      await start(32000);
      expect(isOpen()).toBe(true);
      expect(cap.auth.currentUser.id).toBe(A.id);
      expect(cap.shop.currentTenantId).toBe('shop-a');
      expect(await bill('SAL-1')).toMatchObject({ success: true, queued: true });

      srv.net = 'up';
      await pump(61000);
      expect(srv.sales.map((s) => [s.p_id, s.as, s.p_user_id, s.p_tenant_id])).toEqual([['SAL-1', A.id, A.id, 'shop-a']]);
      expect(await app.outbox.allOps()).toEqual([]);
    });
  }

  it('expired sign-in token that cannot be refreshed: opens, and the bill goes under the same person after the renewal', async () => {
    await usedOnline();
    expireToken();
    srv.net = 'off';
    await start(45000);
    expect(isOpen()).toBe(true);
    expect(cap.auth.sessionStalled).toBe(null);
    expect(await bill('SAL-2')).toMatchObject({ success: true, queued: true });
    expect((await app.outbox.allOps())[0].tenantId).toBe('shop-a');

    srv.net = 'up';
    await pump(61000);
    expect(cap.auth.session?.user?.id).toBe(A.id);
    expect(srv.sales.map((s) => [s.p_id, s.as, s.p_user_id])).toEqual([['SAL-2', A.id, A.id]]);
  });

  it('expired sign-in token on a dead line: open in seconds, not after the long wait', async () => {
    await usedOnline();
    expireToken();
    srv.net = 'off';
    await start(inBrowser ? 6000 : 10000);   // the desktop waits as long for the shop's own read
    expect(isOpen()).toBe(true);
    expect(cap.auth.loading).toBe(false);
  });

  it('expired token on a slow line: open in seconds, and the server\'s word replaces the copy', async () => {
    await usedOnline();
    expireToken();
    srv.users[A.id].status = 'INACTIVE';
    srv.net = 'late';
    await start(5500);
    expect(cap.auth.currentUser?.id).toBe(A.id);
    expect(cap.auth.currentUser.profileMissing).toBeFalsy();
    await pump(20000);
    expect(isOpen()).toBe(false);
    expect(cap.auth.currentUser?.profileMissing).toBe(true);
  });

  for (const status of [500, 429]) {
    it(`the sign-in cannot be renewed (${status}): not signed out, said so, the copy stays, and it opens with the renewal`, async () => {
      await usedOnline();
      expireToken();
      srv.renewalError = status;
      await start(20000);
      expect(cap.auth.currentUser).toBe(null);
      expect(cap.auth.loading).toBe(false);
      expect(cap.auth.sessionStalled).toBeTruthy();   // "Couldn't reach the server", not Login
      for (const f of [...pagehide]) f({ type: 'pagehide' });
      expect(localStorage.getItem(TOKEN)).not.toBe(null);
      await close();
      srv.net = 'off';
      await start(20000);
      expect(isOpen()).toBe(true);
      srv.net = 'up'; srv.renewalError = 0;
      await pump(65000);
      expect(cap.auth.session?.user?.id).toBe(A.id);
      expect(isOpen()).toBe(true);
    });

    it(`the same with the shop open (${status}): nothing is sent as nobody, nothing is removed, and it opens again`, async () => {
      srv.life = 100;   // renewed from 90 seconds before the end
      storeSession(A);
      await start();
      srv.renewalError = status;
      const { putRecords, getRecords } = await import('../lib/offline/cache.js');
      await putRecords('clients', [{ id: 'C1', name: 'Customer', tenant_id: 'shop-a' }]);
      await bill('SAL-7');
      await pump(65000);
      expect(cap.auth.sessionStalled).toBeTruthy();
      expect(srv.renewals).toBeLessThan(12);
      expect((await getRecords('clients')).map((c) => c.id)).toEqual(['C1']);
      srv.renewalError = 0; srv.life = 3600;
      await pump(65000);
      expect(isOpen()).toBe(true);
      expect(cap.auth.sessionStalled).toBe(null);
      expect(srv.sales.map((s) => [s.p_id, s.as])).toEqual([['SAL-7', A.id]]);
    });
  }

  it('the sign-in was ended elsewhere, and the internet is back while the shop is still being read: the sign-in page, not the loading words', async () => {
    await usedOnline();
    expireToken();
    srv.net = 'shopLate';
    await start(5000);
    expect(cap.auth.currentUser?.id).toBe(A.id);
    srv.net = 'up'; srv.refuseRefresh = true;
    await pump(60000);
    expect(cap.auth.currentUser).toBe(null);
    expect(cap.shop.isSyncComplete).toBe(true);
    expect(cap.shop.loading).toBe(false);
  });

  it('a bill made offline survives another close and open', async () => {
    await usedOnline();
    srv.net = 'off';
    await start(32000);
    await bill('SAL-3');
    await close();
    await start(32000);
    expect((await app.outbox.allOps()).map((o) => o.payload.p_id)).toEqual(['SAL-3']);
    await close();
    srv.net = 'up';
    await start(5000);
    expect(srv.sales.map((s) => s.p_id)).toEqual(['SAL-3']);
  });

  it('signed in with the form (not a restored sign-in), closed, opened offline', async () => {
    await start();
    expect(cap.auth.currentUser).toBe(null);
    const { supabase } = await import('../lib/supabase');
    const s = session(A);
    await app.act(async () => { await supabase.auth._saveSession(s); await supabase.auth._notifyAllSubscribers('SIGNED_IN', s); });
    await pump(3000);
    expect(isOpen()).toBe(true);
    await close();
    srv.net = 'off';
    await start(32000);
    expect(isOpen()).toBe(true);
  });

  it('the server is asked again by itself, and its answer replaces the saved one', async () => {
    await usedOnline();
    srv.net = 'off';
    await start(32000);
    expect(cap.auth.currentUser.roles).toEqual(['SALES']);
    srv.users[A.id].roles = ['INVENTORY'];
    srv.net = 'up';
    await pump(31000);
    expect(cap.auth.currentUser.roles).toEqual(['INVENTORY']);
  });
});

describe('what must not open', () => {
  const offlineAgain = async () => { await close(); srv.net = 'off'; await start(45000); };

  it('nobody ever signed in here, or no earlier answer is kept', async () => {
    srv.net = 'off';
    await start(5000);
    expect(isOpen()).toBe(false);
    await close();
    storeSession(A);
    await start(32000);
    expect(isOpen()).toBe(false);
    expect(cap.auth.profileReadFailure).toBeTruthy();
    expect(localStorage.getItem(TOKEN)).not.toBe(null);   // not signed out by a dead line
  });

  it('signed out, also when the sign-out itself had no internet', async () => {
    storeSession(A);
    await start();
    srv.net = 'off';
    await app.act(async () => { const p = cap.auth.logout({ force: true }); await vi.advanceTimersByTimeAsync(40000); await p; });
    await offlineAgain();
    expect(cap.auth.currentUser).toBe(null);
  });

  for (const [state, apply] of [
    ['OFF', () => { srv.users[A.id] = undefined; srv.loginState = 'OFF'; }],
    ['REMOVED', () => { srv.users[A.id] = undefined; srv.loginState = 'REMOVED'; }],
    ['OFF, own row readable', () => { srv.users[A.id].status = 'INACTIVE'; }],
    ['REMOVED, own row readable', () => { srv.users[A.id].deleted_at = '2026-11-28'; srv.loginState = 'REMOVED'; }],
  ]) {
    it(`${state}: closed the moment the server says so, and not opened offline after`, async () => {
      await usedOnline();
      srv.net = 'off';
      await start(32000);
      expect(isOpen()).toBe(true);
      // `undefined` rows still answer: the token is known, the row is not readable.
      const token = JSON.parse(localStorage.getItem(TOKEN)).access_token;
      expect(token).toBeTruthy();
      apply();
      srv.net = 'up';
      await pump(31000);
      expect(isOpen()).toBe(false);
      expect(cap.auth.currentUser?.profileMissing).toBe(true);
      await offlineAgain();
      expect(isOpen()).toBe(false);
    });
  }

  it('the sign-in was ended on the server: Login, and not opened offline after', async () => {
    await usedOnline();
    expireToken();
    srv.net = 'off';
    await start(45000);
    expect(isOpen()).toBe(true);
    srv.refuseRefresh = true;
    srv.net = 'up';
    await pump(61000);
    expect(cap.auth.currentUser).toBe(null);
    await offlineAgain();
    expect(cap.auth.currentUser).toBe(null);
  });

  it('the shop was closed (its status), or is no longer this person\'s', async () => {
    await usedOnline();
    srv.tenants['shop-a'].status = 'SUSPENDED';
    await start();
    await offlineAgain();
    expect(isOpen()).toBe(false);

    await close();
    srv.net = 'up';
    srv.tenants['shop-a'].status = 'ACTIVE';
    storeSession(A);
    await start();
    expect(isOpen()).toBe(true);
    await close();
    delete srv.tenants['shop-a'];
    await start();
    await offlineAgain();
    expect(isOpen()).toBe(false);
  });

  it('a refusal is an answer: the saved copy is not used, at start or later', async () => {
    await usedOnline();
    srv.net = 'off';
    await start(32000);
    expect(isOpen()).toBe(true);
    srv.usersRefusal = { code: '42501', message: 'permission denied for table users' };
    srv.net = 'up';
    await pump(31000);
    expect(cap.auth.currentUser).toBe(null);
    expect(cap.auth.profileReadFailure?.code).toBe('42501');
    await offlineAgain();
    expect(isOpen()).toBe(false);

    await close();
    srv.usersRefusal = null;
    srv.net = 'up';
    await usedOnline();
    srv.usersRefusal = { code: 'PGRST301', message: 'JWT invalid' };
    await start(5000);
    expect(cap.auth.currentUser).toBe(null);
    await offlineAgain();
    expect(isOpen()).toBe(false);
  });

  for (const [what, value] of [['text', 'yesterday'], ['a date text', '2026-11-29'], ['NaN', NaN], ['no end', Infinity], ['true', true]]) {
    it(`the time of the last check is not a number (${what}): not opened`, async () => {
      await usedOnline();
      const { getMeta, setMeta } = await import('../lib/offline/cache.js');
      await setMeta('authBootstrap', { ...(await getMeta('authBootstrap')), validatedAt: value });
      await offlineAgain();
      expect(isOpen()).toBe(false);
    });
  }

  for (const roles of ['OWNER', { 0: 'OWNER' }, 7, null]) {
    it(`saved roles that are not a list (${JSON.stringify(roles)}): no rights, and no crash`, async () => {
      await usedOnline();
      const { getMeta, setMeta } = await import('../lib/offline/cache.js');
      await setMeta(`cachedProfile:${A.id}`, { ...(await getMeta(`cachedProfile:${A.id}`)), roles });
      await offlineAgain();
      expect(isOpen()).toBe(true);
      expect(cap.auth.currentUser.roles).toEqual([]);
      expect(!!cap.auth.isOwner).toBe(false);
      expect(cap.auth.hasPermission('sales')).toBe(false);
    });
  }

  it('a shared computer: the last person\'s shop only, never the one before', async () => {
    await usedOnline(A);
    await usedOnline(B);
    srv.net = 'off';
    await start(32000);
    expect([cap.auth.currentUser.id, cap.shop.currentTenantId]).toEqual([B.id, 'shop-b']);
    await close();
    storeSession(A);
    await start(32000);
    expect(isOpen()).toBe(false);
  });

  it('roles and plan are the last good answer\'s, not more', async () => {
    await usedOnline();
    srv.users[A.id] = { ...srv.users[A.id], roles: ['OWNER'] };   // not seen by this computer yet
    srv.tenants['shop-a'].plan = 'PRO';
    srv.net = 'off';
    await start(32000);
    expect(cap.auth.currentUser.roles).toEqual(['SALES']);
    expect(cap.auth.isOwner).toBe(false);
    expect(cap.shop.currentTenant.plan).toBe('GROWTH');
  });

  it('keeps the time limit: 30 days on this plan, a clock moved back locks, an answer unlocks', async () => {
    await usedOnline();
    srv.net = 'off';
    vi.setSystemTime(START + 29 * DAY);
    await start(45000);
    expect(isOpen()).toBe(true);
    expect(cap.auth.offlineLock).toBe(null);
    await close();
    vi.setSystemTime(START + 5 * DAY);
    await start(45000);
    expect(cap.auth.offlineLock?.reason).toBe('clock');
    await close();
    vi.setSystemTime(START + 31 * DAY);
    await start(45000);
    expect(cap.auth.offlineLock).toMatchObject({ reason: 'expired', graceDays: 30, daysOffline: 31 });
    srv.net = 'up';
    await pump(61000);
    expect(cap.auth.offlineLock).toBe(null);
    expect(isOpen()).toBe(true);
  });
});

describe('Sign out', () => {
  const stored = () => localStorage.getItem(TOKEN);
  /** Presses Sign out; how long it took on the test clock, null = still not done after `ms`. */
  const pressSignOut = async (ms = 20000) => {
    const from = Date.now(); let took = null;
    cap.auth.logout({ force: true }).then(() => { took = Date.now() - from; });
    for (let t = 0; t < ms && took === null; t += 250) await pump(250);
    return took;
  };
  /** The next person opens the app: without internet, then with it. */
  const nextPersonSeesNothing = async () => {
    await close();
    srv.net = 'off';
    await start(45000);
    expect(cap.auth.currentUser).toBe(null);
    expect(cap.shop.currentTenantId).toBeFalsy();
    srv.net = 'up';
    await pump(61000);
    expect(cap.auth.currentUser).toBe(null);
    expect(stored()).toBe(null);
  };
  let reload;
  beforeEach(() => { reload = vi.spyOn(window.location, 'reload').mockImplementation(() => {}); });

  it('opened offline with an expired token: done in seconds, and the shop is gone', async () => {
    await usedOnline();
    expireToken();
    srv.net = 'off';
    await start(45000);
    expect(isOpen()).toBe(true);
    const took = await pressSignOut();
    expect(took).not.toBe(null);
    expect(took).toBeLessThan(6000);
    expect(cap.auth.currentUser).toBe(null);
    expect(stored()).toBe(null);
    await pump(1000);
    expect(reload).toHaveBeenCalledTimes(1);
    await nextPersonSeesNothing();
  });

  for (const net of ['off', 'slow']) {
    it(`opened with internet, which then went (${net}) and the token ran out: done in seconds`, async () => {
      storeSession(A);
      await start();
      srv.net = net;
      await pump(2 * 3600 * 1000 / 60);   // a few refresh rounds
      expireToken();
      await pump(35000);
      const took = await pressSignOut();
      expect(took).not.toBe(null);
      expect(took).toBeLessThan(7000);
      expect(stored()).toBe(null);
      await nextPersonSeesNothing();
    });
  }

  for (const [what, opened] of [['opened offline', 'off'], ['opened with internet', 'up']]) {
    it(`${what}, expired token, app closed right after the press`, async () => {
      await usedOnline();
      if (opened === 'off') expireToken();
      srv.net = opened;
      await start(45000);
      expect(isOpen()).toBe(true);
      srv.net = 'off';
      if (opened === 'up') expireToken();
      cap.auth.logout({ force: true });
      await pump(250);
      for (const f of [...pagehide]) f({ type: 'pagehide' });
      await nextPersonSeesNothing();
    });
  }

  it('a renewal still running does not bring the sign-in back', async () => {
    storeSession(A);
    await start();
    expireToken();
    srv.net = 'held';
    const { supabase } = await import('../lib/supabase');
    supabase.auth.getSession();
    await pump(500);
    expect(srv.release).toBeTypeOf('function');
    const took = await pressSignOut();
    expect(took).toBeLessThan(7000);
    expect(stored()).toBe(null);
    srv.release();
    await pump(3000);
    expect(stored()).toBe(null);
    expect(cap.auth.currentUser).toBe(null);
    expect(cap.auth.session).toBe(null);
    await nextPersonSeesNothing();
  });

  it('with internet: the server is told, no restart, and the same person can sign in and open offline again', async () => {
    storeSession(A);
    await start();
    expect(await pressSignOut()).toBeLessThan(2000);
    expect(srv.logouts).toBe(1);
    expect(stored()).toBe(null);
    await pump(1000);
    expect(reload).not.toHaveBeenCalled();
    const { supabase } = await import('../lib/supabase');
    const s = session(A);
    await app.act(async () => { await supabase.auth._saveSession(s); await supabase.auth._notifyAllSubscribers('SIGNED_IN', s); });
    await pump(3000);
    expect(isOpen()).toBe(true);
    await close();
    srv.net = 'off';
    await start(32000);
    expect(isOpen()).toBe(true);
  });
});
});

describe('a browser, which may be shared', () => {
  beforeAll(() => { browser = true; });
  const signOut = async () => {
    let done = false;
    cap.auth.logout({ force: true }).then(() => { done = true; });
    for (let t = 0; t < 20000 && !done; t += 250) await pump(250);
    expect(done).toBe(true);
    await pump(500);
  };
  const lists = async () => (await import('../lib/offline/cache.js')).getRecords('clients');
  const readAList = async () => (await import('../lib/offline/cache.js')).putRecords('clients', [{ id: 'C1', name: 'Customer', tenant_id: 'shop-a' }]);
  beforeEach(() => { vi.spyOn(window.location, 'reload').mockImplementation(() => {}); });

  it('a free shop: 7 days, not more', async () => {
    srv.tenants['shop-a'].plan = 'FREE';
    await usedOnline();
    srv.net = 'off';
    vi.setSystemTime(START + 6 * DAY);
    await start(45000);
    expect(isOpen()).toBe(true);
    expect(cap.auth.offlineLock).toBe(null);
    await close();
    vi.setSystemTime(START + 8 * DAY);
    await start(45000);
    expect(cap.auth.offlineLock).toMatchObject({ reason: 'expired', graceDays: 7 });
  });

  it('a tab left open without internet meets the limit too, and an answer ends it', async () => {
    srv.tenants['shop-a'].plan = 'FREE';
    storeSession(A);
    await start();
    srv.net = 'off';
    vi.setSystemTime(START + 8 * DAY);
    for (let i = 0; i < 6 && !cap.auth.offlineLock; i += 1) { await app.act(async () => { await vi.advanceTimersByTimeAsync(900000); }); await pump(5000); }
    expect(cap.auth.offlineLock).toMatchObject({ reason: 'expired', graceDays: 7 });
    await close();
    srv.net = 'up';
    await start(5000);
    expect(cap.auth.offlineLock).toBe(null);
    expect(isOpen()).toBe(true);
  });

  describe('a line that stays slow (every answer over 4 seconds)', () => {
    for (const [what, apply, sees] of [
      ['switched off', () => { srv.users[A.id].status = 'INACTIVE'; }, () => expect(isOpen()).toBe(false)],
      ['switched off, own row not readable', () => { srv.users[A.id] = undefined; srv.loginState = 'OFF'; }, () => expect(isOpen()).toBe(false)],
      ['other roles', () => { srv.users[A.id].roles = ['DRIVER']; }, () => expect(cap.auth.currentUser.roles).toEqual(['DRIVER'])],
    ]) {
      it(`${what}: the first answer counts, however late`, async () => {
        await usedOnline();
        apply();
        srv.net = 'late';
        await start(5000);
        expect(isOpen()).toBe(true);   // meanwhile, from the saved copy
        expect(cap.auth.currentUser.roles).toEqual(['SALES']);
        await pump(12000);
        sees();
        expect(srv.userReads).toHaveLength(1);
      });
    }

    it('answers that take 20 seconds count too, at the start and when asked again', async () => {
      await usedOnline();
      srv.net = 'off';
      await start(8000);
      expect(isOpen()).toBe(true);
      srv.users[A.id].roles = ['DRIVER'];
      srv.net = 'late'; srv.delay = 12000;
      await pump(75000);
      expect(cap.auth.currentUser.roles).toEqual(['DRIVER']);
    });
  });

  it('a server that hangs is asked with growing pauses, not without one', async () => {
    await usedOnline();
    srv.net = 'hangs';
    await start(6000);
    expect(isOpen()).toBe(true);
    for (let i = 0; i < 60; i += 1) await pump(20000);   // 20 minutes
    const gaps = srv.userReads.slice(1).map((t, i) => t - srv.userReads[i]);
    expect(srv.userReads.length).toBeGreaterThan(3);
    expect(srv.userReads.length).toBeLessThan(12);
    expect(Math.min(...gaps)).toBeGreaterThan(30000);
    expect(gaps.at(-1)).toBeGreaterThan(200000);
    expect(isOpen()).toBe(true);
  });

  it('a slow line: open in seconds from the saved copy', async () => {
    await usedOnline();
    srv.net = 'slow';
    await start(6000);
    expect(isOpen()).toBe(true);
  });

  it('sign out removes the saved answers and the lists', async () => {
    storeSession(A);
    await start();
    await readAList();
    expect(kept.size).toBeGreaterThan(0);
    await signOut();
    expect(kept.size).toBe(0);
    expect(await lists()).toEqual([]);
  });

  it('sign out with a bill not sent: the bill and the lists stay, and the shop does not open', async () => {
    await usedOnline();
    srv.net = 'off';
    await start(45000);
    await readAList();
    await bill('SAL-9');
    await signOut();
    expect((await app.outbox.allOps()).map((o) => o.payload.p_id)).toEqual(['SAL-9']);
    expect((await lists()).map((c) => c.id)).toEqual(['C1']);
    await close();
    await start(45000);
    expect(isOpen()).toBe(false);
  });

  for (const status of [500, 503]) {
    it(`Sign out on the closed screen (${status} from the start) with a bill waiting: the person's saved row and check go, the bill stays`, async () => {
      await usedOnline();
      srv.net = 'off';
      await start(32000);
      await bill('SAL-10');
      await close();
      const { getMeta } = await import('../lib/offline/cache.js');
      await (await import('../lib/offline/cache.js')).setMeta('authBootstrap', { ...(await getMeta('authBootstrap')), tenantId: 'other' });   // so the copy may not open it
      expireToken();
      srv.net = 'up'; srv.renewalError = status;
      await start(20000);
      expect(cap.auth.currentUser).toBe(null);
      expect(cap.auth.sessionStalled).toBeTruthy();
      await signOut();
      const cache = await import('../lib/offline/cache.js');
      expect(await cache.getMeta(`cachedProfile:${A.id}`)).toBe(null);
      expect(await cache.getMeta('authBootstrap')).toBe(null);
      expect(localStorage.getItem(TOKEN)).toBe(null);
      expect((await app.outbox.allOps()).map((o) => o.payload.p_id)).toEqual(['SAL-10']);
    });
  }

  it('a login switched off: the saved answers and the lists go too', async () => {
    storeSession(A);
    await start();
    await readAList();
    await close();
    srv.users[A.id].status = 'INACTIVE';
    await start(5000);
    expect(isOpen()).toBe(false);
    expect(await lists()).toEqual([]);
  });

  it('answers that come after the sign-out are removed too, now or at the next start', async () => {
    storeSession(A);
    await start();
    await signOut();
    await readAList();                       // a screen's read that ended after
    kept.set('https://fake.supabase.co/rest/v1/clients', '[]');
    await pump(36000);
    expect(kept.size).toBe(0);
    expect(await lists()).toEqual([]);

    storeSession(A);
    await close();
    await start();
    await signOut();
    await readAList();
    await close();                           // the page was closed before the second round
    await start(2000);
    expect(await lists()).toEqual([]);
  });

  it('the next person signs in at once, and the answers for the one before come after: not kept here', async () => {
    let answer; srv.rows = new Promise((r) => { answer = r; });
    storeSession(A);
    await start();
    const { getRecords } = await import('../lib/offline/cache.js');   // after the start, which loads every file anew
    const { supabase } = await import('../lib/supabase');
    await signOut();
    const s = session(B);
    await app.act(async () => { await supabase.auth._saveSession(s); await supabase.auth._notifyAllSubscribers('SIGNED_IN', s); });
    await pump(1500);
    expect(cap.shop.currentTenantId).toBe('shop-b');
    answer();
    await pump(8000);   // a list waiting behind others is asked for only now
    await (await import('../lib/offline/outbox.js')).setActiveOwner(null);   // every shop's rows, not only the open one's
    for (const table of ['clients', 'products']) {
      expect((await getRecords(table)).filter((r) => r.tenant_id === 'shop-a')).toEqual([]);
    }
    expect((await getRecords('clients')).map((r) => r.id)).toEqual([`${B.id}-row`]);
  });

  it('the next person signs in at once: the second round leaves their lists alone', async () => {
    storeSession(A);
    await start();
    await signOut();
    const { supabase } = await import('../lib/supabase');
    const s = session(B);
    await app.act(async () => { await supabase.auth._saveSession(s); await supabase.auth._notifyAllSubscribers('SIGNED_IN', s); });
    await pump(3000);
    await (await import('../lib/offline/cache.js')).putRecords('clients', [{ id: 'C2', name: 'Theirs', tenant_id: 'shop-b' }]);
    await pump(40000);
    expect(isOpen()).toBe(true);
    expect((await lists()).map((c) => c.id)).toEqual(['C2']);
  });

  const secondTab = () => {
    const heard = new Set();
    const add = window.addEventListener;
    window.addEventListener = (t, f, ...o) => { if (t === 'storage') heard.add(f); return add.call(window, t, f, ...o); };
    return async () => { await app.act(async () => { for (const f of heard) f({ key: TOKEN, newValue: null }); }); };
  };

  it('another tab only lost the sign-in for a moment (a 500): this tab stays open, the lists stay', async () => {
    const tell = secondTab();
    storeSession(A);
    await start();
    await readAList();
    const was = localStorage.getItem(TOKEN);
    localStorage.removeItem(TOKEN);
    await tell();
    await pump(1000);
    localStorage.setItem(TOKEN, was);   // the other tab put it back
    await pump(5000);
    expect(isOpen()).toBe(true);
    expect((await lists()).map((c) => c.id)).toEqual(['C1']);
  });

  it('the stored sign-in is gone and nobody says why: this tab closes, and removes nothing', async () => {
    const tell = secondTab();
    storeSession(A);
    await start();
    await readAList();
    localStorage.removeItem(TOKEN);
    await tell();
    await pump(5000);
    expect(cap.auth.currentUser).toBe(null);
    expect((await lists()).map((c) => c.id)).toEqual(['C1']);
  });

  it('signed out in another tab without internet: this tab closes the shop as well', async () => {
    const heard = new Set();
    const add = window.addEventListener;
    window.addEventListener = (t, f, ...o) => { if (t === 'storage') heard.add(f); return add.call(window, t, f, ...o); };
    storeSession(A);
    await start();
    expect(isOpen()).toBe(true);
    // As that tab does it: the saved copy is forgotten first.
    await (await import('../lib/offlineOpen.js')).forgetSavedSignIn(A.id);
    localStorage.removeItem(TOKEN);
    await app.act(async () => { for (const f of heard) f({ key: TOKEN, newValue: null }); });
    await pump(1000);
    expect(cap.auth.currentUser).toBe(null);
    await close();
    srv.net = 'off';
    await start(45000);
    expect(isOpen()).toBe(false);
  });

  it('a page not kept on this device is not reloaded without internet', async () => {
    await usedOnline();
    navigator.serviceWorker = undefined;
    srv.net = 'off';
    await start(45000);
    await signOut();
    expect(window.location.reload).not.toHaveBeenCalled();
    expect(cap.auth.currentUser).toBe(null);
  });
});
