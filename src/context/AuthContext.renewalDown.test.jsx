import React from 'react';
import 'fake-indexeddb/auto';
import { describe, it, expect, vi, beforeAll, beforeEach, afterEach } from 'vitest';
import { installMiniDom } from '../test/miniDom.js';

/**
 * The sign-in cannot be renewed for a while (its service answers 503) and
 * everything else answers. Nothing may go out as nobody while a sign-in is
 * stored here: the server would answer every list with "none".
 *
 * Real pieces: AuthProvider, TenantProvider, useSales, SyncDiagnostics, the
 * supabase client, the local database, the send queue. Only `fetch` is a
 * stand-in, with the browser's service worker (pwaCaching.js) in front of it.
 */
vi.mock('../lib/realtime', () => ({ realtimeEnabled: () => false, default: () => false, LIVE_SURFACES: [] }));
vi.mock('./NotificationContext', () => ({ useNotifications: () => ({ addNotification: () => {}, notifications: [] }) }));
vi.setConfig({ testTimeout: 60_000, hookTimeout: 60_000 });

globalThis.React = React;
const realTimeout = globalThis.setTimeout;
const START = new Date('2026-11-29T12:00:00+05:30').getTime();
const A = { id: 'u-a', email: 'a@example.test' };
const B = { id: 'u-b', email: 'b@example.test' };
const TOKEN = 'sm-auth-token';
const CUSTOMER = { id: 'C1', name: 'Customer', tenant_id: 'shop-a', updated_at: '2026-11-01T00:00:00Z' };

let srv; let dom; let app; let cap; let kept;
let browser = false;

const json = (body, status = 200) => new Response(JSON.stringify(body), { status, headers: { 'Content-Type': 'application/json' } });
const session = (user) => {
  const access_token = `t-${user.id}-${srv.tokens += 1}`;
  const expires_at = Math.floor(Date.now() / 1000) + srv.life;
  srv.ends[access_token] = expires_at;
  return { access_token, refresh_token: `r-${user.id}`, token_type: 'bearer', expires_in: srv.life, expires_at, user: { ...user, aud: 'authenticated' } };
};

/** As the real server: a run-out token is refused, and nobody sees no rows and may call nothing. */
async function serve(url, init) {
  const path = url.pathname;
  const method = init.method || 'GET';
  if (path === '/auth/v1/token') {
    srv.renewals += 1;
    if (srv.renewal) return json({ code: 'x', error_code: srv.renewal === 400 ? 'refresh_token_not_found' : 'x', msg: 'no' }, srv.renewal);
    return json(session([A, B].find((u) => `r-${u.id}` === JSON.parse(init.body).refresh_token)));
  }
  if (!path.startsWith('/rest/')) return json({});
  const who = String(new Headers(init.headers).get('authorization')).replace('Bearer ', '');
  const uid = who === 'anon' ? null : who.split('-').slice(1, 3).join('-');
  if (!uid) srv.asNobody.push(`${method} ${path.replace('/rest/v1/', '')}`);
  if (uid && srv.ends[who] <= Date.now() / 1000) return json({ code: 'PGRST303', message: 'JWT expired' }, 401);
  if (!uid && path.includes('/rpc/')) return json({ code: '42501', message: 'permission denied for function' }, 401);
  const table = path.split('/').pop();
  if (table === 'process_sale') { srv.sales.push({ as: uid, ...JSON.parse(init.body) }); return json({ success: true }); }
  if (method !== 'GET') { if (uid) srv.changed.push([method, table]); return json([]); }
  if (!uid) return json([]);
  if (table === 'users') return json([srv.users[uid]]);
  if (table === 'tenants') return json([{ id: srv.users[uid].tenant_id, name: 'Shop', plan: 'GROWTH', status: 'ACTIVE' }]);
  if (table === 'clients') return json([CUSTOMER]);
  return json([]);
}
async function fromPage(input, init = {}) {
  const url = new URL(typeof input === 'string' ? input : input.url || input);
  const res = await serve(url, init);
  const saves = browser && (init.method || 'GET') === 'GET' && url.pathname.startsWith('/rest/')
    && new Headers(init.headers).get('x-client-info') !== 'bookledger-network-only';
  if (saves && res.status === 200) kept.set(url.href, await res.clone().text());
  return res;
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
async function start(ms = 3000) {
  vi.resetModules();
  const R = await import('react');
  const { createRoot } = await import('react-dom/client');
  const { MemoryRouter } = await import('react-router-dom');
  const { AuthProvider, useAuth } = await import('./AuthContext.jsx');
  const { TenantProvider, useTenant } = await import('./TenantContext.jsx');
  const { useSales } = await import('../hooks/useSales.js');
  const { default: SyncDiagnostics } = await import('../pages/SyncDiagnostics.jsx');
  const outbox = await import('../lib/offline/outbox.js');
  const { supabase } = await import('../lib/supabase.js');
  await Promise.all([
    import('../lib/offlineOpen.js'), import('../lib/offline/authGuard.js'), import('../lib/offline/mode.js'),
    import('../lib/offline/cache.js'), import('../lib/offline/shopSwitch.js'), import('../lib/offline/syncEngine.js'),
  ]);
  cap = { page: null };
  const Till = () => { cap.sales = useSales(useTenant().currentTenantId); return null; };
  const Probe = () => {
    cap.auth = useAuth(); cap.shop = useTenant();
    const [page, setPage] = R.useState(false);
    cap.openDiagnostics = () => setPage(true);
    return cap.shop.currentTenantId ? R.createElement(R.Fragment, null, R.createElement(Till), page && R.createElement(MemoryRouter, null, R.createElement(SyncDiagnostics))) : null;
  };
  const root = createRoot(dom.container);
  app = { act: R.act, root, outbox, supabase };
  await R.act(async () => { root.render(R.createElement(AuthProvider, null, R.createElement(TenantProvider, null, R.createElement(Probe)))); });
  await pump(ms);
}
async function close() {
  if (!app) return;
  await app.supabase.auth.stopAutoRefresh();
  await app.act(async () => app.root.unmount());
  app = null;
}
const store = (user) => localStorage.setItem(TOKEN, JSON.stringify(session(user)));
const isOpen = () => !!cap.auth.currentUser && !cap.auth.currentUser.profileMissing && !!cap.shop.currentTenantId;
/** Open with a token that soon runs out, and whose renewal then fails. */
async function openThenRenewalDown() {
  srv.life = 100;
  store(A);
  await start();
  expect(isOpen()).toBe(true);
  srv.renewal = 503;
  await pump(120_000);
}
const clientsList = async (show) => {
  const { readCacheThenRevalidate } = await import('../lib/offline/hookAdapter.js');
  return readCacheThenRevalidate('clients', () => app.supabase.from('clients').select('*').eq('tenant_id', 'shop-a'), (rows) => show(rows.map((r) => r.id)));
};
const bill = async (id) => {
  let res;
  await app.act(async () => {
    const p = cap.sales.placeSale({ id, clientId: 'WALKIN', items: [{ productId: 'P1', name: 'Item', quantity: 1, price: 10 }], totalAmount: 10, status: 'COMPLETED' });
    for (let i = 0; i < 40; i += 1) { await vi.advanceTimersByTimeAsync(50); await new Promise((r) => globalThis.setImmediate(r)); }
    res = await p;
  });
  return res;
};
const press = async (label) => {
  const find = (n) => (n.nodeName === 'BUTTON' && n.textContent.trim() === label ? n : n.childNodes?.map(find).find(Boolean));
  const button = find(dom.container);
  await app.act(async () => { button[Object.keys(button).find((k) => k.startsWith('__reactProps$'))].onClick({}); });
};

beforeEach(() => {
  vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout', 'setInterval', 'clearInterval', 'Date'], now: START });
  dom = installMiniDom();
  Object.defineProperty(globalThis, 'navigator', { value: { userAgent: browser ? 'Mozilla/5.0 Chrome/140' : 'Electron/30.0', ...(browser && { serviceWorker: { controller: {} } }), platform: 'node', onLine: true, language: 'en' }, configurable: true, writable: true });
  vi.stubEnv('VITE_SUPABASE_URL', 'https://fake.supabase.co');
  vi.stubEnv('VITE_SUPABASE_ANON_KEY', 'anon');
  srv = {
    tokens: 0, life: 3600, ends: {}, renewal: 0, renewals: 0, sales: [], changed: [], asNobody: [],
    users: Object.fromEntries([[A, 'shop-a'], [B, 'shop-b']].map(([u, shop]) => [u.id, { ...u, name: u.id, tenant_id: shop, roles: ['OWNER'], status: 'ACTIVE' }])),
  };
  kept = new Map();
  globalThis.fetch = (input, init) => Promise.resolve().then(() => fromPage(input, init));
  globalThis.caches = { delete: async () => { kept.clear(); return true; } };
  for (const m of ['error', 'warn', 'info']) vi.spyOn(console, m).mockImplementation(() => {});
});
afterEach(async () => {
  await close();
  dom.cleanup();
  delete globalThis.caches;
  globalThis.indexedDB = new (await import('fake-indexeddb')).IDBFactory();
  vi.useRealTimers(); vi.unstubAllEnvs(); vi.restoreAllMocks();
});

describe.each([['desktop', false], ['browser', true]])('%s: the sign-in cannot be renewed for a while', (_kind, inBrowser) => {
  beforeAll(() => { browser = inBrowser; });

  it('no list turns empty, the copies stay, nothing goes as nobody; the bill goes once after the renewal', async () => {
    await openThenRenewalDown();
    const { getRecords, putRecords } = await import('../lib/offline/cache.js');
    await putRecords('clients', [CUSTOMER]);
    const before = new Map(kept);
    let shown = 'the copy';
    expect((await clientsList((ids) => { shown = ids; })).map((r) => r.id)).toEqual(['C1']);
    expect(await bill('SAL-1')).toMatchObject({ success: true, queued: true });
    await pump(1_200_000);
    expect(srv.asNobody).toEqual([]);
    expect(shown).toBe('the copy');
    expect((await getRecords('clients')).map((r) => r.id)).toEqual(['C1']);
    expect(kept).toEqual(before);
    expect(isOpen()).toBe(true);
    expect(srv.sales).toEqual([]);
    expect((await app.outbox.allOps()).map((o) => o.payload.p_id)).toEqual(['SAL-1']);

    srv.renewal = 0; srv.life = 3600;
    await pump(65_000);
    const { syncNow } = await import('../lib/offline/syncEngine.js');
    syncNow();
    await pump(20_000);
    expect(srv.sales.map((s) => [s.p_id, s.as])).toEqual([['SAL-1', A.id]]);
    expect(await app.outbox.allOps()).toEqual([]);
    await clientsList((ids) => { shown = ids; });
    await pump(5000);
    expect(shown).toEqual(['C1']);
  });

  it('Retry in Sync Diagnostics: a removal that did not go is kept, not taken for done', async () => {
    await openThenRenewalDown();
    const opId = await app.outbox.enqueue({ table: 'expenses', type: 'delete', payload: { id: 'EXP-1', tenant_id: 'shop-a' } });
    const givenUp = () => app.outbox.bumpAttempts(opId, { lastError: 'busy', lastCode: 'SRV-01', status: 'FAILED' });
    await givenUp();
    await app.act(async () => cap.openDiagnostics());
    await pump(500);
    await press('Retry');
    await pump(600_000);
    expect((await app.outbox.allOps()).map((o) => o.payload.id)).toEqual(['EXP-1']);
    expect(dom.container.textContent).toContain('Removal of expense was not sent');
    srv.renewal = 0; srv.life = 3600;
    await pump(65_000);
    await givenUp();
    await pump(500);
    await press('Retry');
    await pump(5000);
    expect(srv.changed).toContainEqual(['PATCH', 'expenses']);
    expect(await app.outbox.allOps()).toEqual([]);
  });

  it('signing out in the middle: the sign-in page, and the next person signs in', async () => {
    await openThenRenewalDown();
    await app.act(async () => { const p = cap.auth.logout({ force: true }); await vi.advanceTimersByTimeAsync(60_000); await p; });
    await pump(35_000);
    expect(cap.auth.currentUser).toBe(null);
    expect(localStorage.getItem(TOKEN)).toBe(null);
    srv.renewal = 0; srv.life = 3600;
    const s = session(B);
    await app.act(async () => { await app.supabase.auth._saveSession(s); await app.supabase.auth._notifyAllSubscribers('SIGNED_IN', s); });
    await pump(5000);
    expect(isOpen()).toBe(true);
    expect(cap.shop.currentTenantId).toBe('shop-b');
  });

  it('another tab renewed it, or signed out: this one asks as the person, or as before', async () => {
    await openThenRenewalDown();
    srv.life = 3600;
    store(A);
    const ask = async () => {
      let res;
      app.supabase.from('clients').select('*').eq('tenant_id', 'shop-a').then((r) => { res = r; });
      for (let i = 0; i < 90 && !res; i += 1) await pump(1000);
      return res;
    };
    expect((await ask()).data.map((r) => r.id)).toEqual(['C1']);
    localStorage.removeItem(TOKEN);
    expect(await ask()).toMatchObject({ error: null, data: [] });
  });

  for (const how of ['while the shop is open', 'when the app is opened']) {
    it(`the server refuses the stored sign-in ${how}: the sign-in page, not "no connection"`, async () => {
      if (how === 'while the shop is open') { await openThenRenewalDown(); srv.renewal = 400; } else {
        srv.life = -60; store(A); srv.renewal = 400;
        await start(5000);
      }
      await pump(65_000);
      expect(cap.auth.currentUser).toBe(null);
      expect(cap.auth.loading).toBe(false);
      expect(cap.auth.sessionStalled ?? null).toBe(null);
      expect(cap.auth.profileReadFailure ?? null).toBe(null);
      expect(cap.shop.loading).toBe(false);
      expect(localStorage.getItem(TOKEN)).toBe(null);
    });
  }

  for (const raw of ['not json', '{"access_token":"t-u-a-1"', JSON.stringify({ access_token: 'x' })]) {
    it(`the stored sign-in is broken (${raw.slice(0, 16)}): the sign-in page`, async () => {
      localStorage.setItem(TOKEN, raw);
      await start(20_000);
      expect(cap.auth.currentUser).toBe(null);
      expect(cap.auth.loading).toBe(false);
      expect(cap.auth.sessionStalled ?? null).toBe(null);
      let res;
      app.supabase.from('clients').select('*').then((r) => { res = r; });
      await pump(3000);
      expect(res).toMatchObject({ error: null, data: [] });
    });
  }
});
