import 'fake-indexeddb/auto';
import React from 'react';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { installMiniDom } from '../test/miniDom.js';
import { fakePostgrest } from '../lib/fakePostgrest.testutil.js';

/**
 * The Dashboard's "not on the suppliers list" note, in a local-first web
 * shop with no saved copy. Every hook and the cache run for real; only the
 * server is fake, and the supplier list can be slow or refused. The note may
 * only come from what the server answered.
 */
const T = 'shop-a';
const now = new Date().toISOString();
const row = (o) => ({ tenant_id: T, deleted_at: null, created_at: now, updated_at: now, ...o });
const kept = row({ id: 's1', name: 'Kept Supplier' });
const removed = row({ id: 's2', name: 'Removed Supplier', deleted_at: now });
const bill = (id, s, total) => row({ id, supplier_id: s.id, supplier_name: s.name, date: now.slice(0, 10), payment_type: 'CREDIT', total_amount: total, paid_amount: 0 });

let dom; let act; let root; let pg; const slow = {}; const refuse = {};
const wait = (ms) => act(async () => { await new Promise((r) => setTimeout(r, ms)); });
const until = async (ok, ms = 15000) => { for (let i = 0; i < ms / 50 && !ok(); i++) await wait(50); };   // eslint-disable-line no-await-in-loop
const page = () => dom.container.textContent.replace(/\s+/g, ' ');
const NOTE = 'not on the suppliers list';

const open = async ({ agent = 'Mozilla/5.0 Chrome/131', before } = {}) => {
  vi.resetModules();
  globalThis.indexedDB = new IDBFactory();
  dom = installMiniDom();
  window.location.pathname = '/';
  globalThis.matchMedia = (q) => ({ matches: String(q).includes('reduce'), addListener() {}, removeListener() {}, addEventListener() {}, removeEventListener() {} });
  Object.defineProperty(globalThis, 'navigator', { value: { userAgent: agent, onLine: true, language: 'en' }, configurable: true, writable: true });
  localStorage.setItem('sm-auth-token', JSON.stringify({
    access_token: 't', refresh_token: 'r', token_type: 'bearer', expires_in: 3600, expires_at: Math.floor(Date.now() / 1000) + 86400, user: { id: 'u1', aud: 'authenticated' },
  }));
  vi.stubEnv('VITE_SUPABASE_URL', 'https://fake.supabase.co'); vi.stubEnv('VITE_SUPABASE_ANON_KEY', 'anon');
  pg = fakePostgrest({ suppliers: [kept, removed], purchases: [bill('p1', kept, 900), bill('p2', removed, 630)] });
  globalThis.fetch = async (...a) => {
    const table = String(a[0]?.url || a[0]).match(/\/rest\/v1\/(\w+)/)?.[1];
    if ((a[1]?.method || 'GET') === 'GET') {
      await slow[table];
      if (refuse[table]) return new Response('{"message":"permission denied"}', { status: 403 });
    }
    return pg.fetch(...a);
  };
  globalThis.React = React;
  vi.doMock('../context/TenantContext', () => ({
    useTenant: () => ({ currentTenantId: T, currentTenant: { id: T, name: 'Shop A', plan: 'PRO' }, businessProfile: { currencySymbol: '₹' } }),
  }));
  vi.doMock('../context/AuthContext', () => ({ useAuth: () => ({ currentUser: { id: 'u1', roles: ['TENANT_ADMIN'] }, isOwner: true, hasPermission: () => true }) }));
  vi.doMock('../context/NotificationContext', () => ({ useNotifications: () => ({ addNotification: () => {}, notifications: [] }) }));
  vi.doMock('../lib/realtime', () => ({ realtimeEnabled: () => false, default: () => false, LIVE_SURFACES: [] }));
  vi.doMock('../components/AppLayout', () => ({ DashboardQuickActions: () => null }));
  vi.doMock('recharts', () => {
    const none = () => null;
    const pass = ({ children }) => React.createElement(React.Fragment, null, children);
    return Object.fromEntries(['BarChart', 'AreaChart', 'LineChart', 'PieChart', 'Pie', 'Bar', 'Area', 'Line', 'XAxis', 'YAxis', 'CartesianGrid', 'Tooltip', 'Legend', 'Cell']
      .map((k) => [k, none]).concat([['ResponsiveContainer', pass]]));
  });
  const mode = await import('../lib/offline/mode.js');
  mode.configureLocalFirst(T);
  expect(mode.localFirstEnabled()).toBe(true);
  await before?.();
  ({ act } = await import('react'));
  const { createRoot } = await import('react-dom/client');
  const { MemoryRouter } = await import('react-router-dom');
  const { default: Dashboard } = await import('./Dashboard.jsx');
  root = createRoot(dom.container);
  await act(async () => { root.render(<MemoryRouter><Dashboard /></MemoryRouter>); });
};

beforeEach(() => {
  for (const o of [slow, refuse]) for (const k of Object.keys(o)) delete o[k];
  vi.spyOn(console, 'error').mockImplementation(() => {}); vi.spyOn(console, 'warn').mockImplementation(() => {});
});
afterEach(async () => { await act(async () => root.unmount()); dom.cleanup(); vi.unstubAllEnvs(); vi.restoreAllMocks(); });

const readOf = (table) => pg.requests.some((r) => r.table === table);

describe('Dashboard: the note on a supplier no longer listed', () => {
  it('says nothing while the supplier list is slow, then names only the removed one', async () => {
    let go; slow.suppliers = new Promise((r) => { go = r; });
    await open();
    await wait(1500);
    expect(page()).not.toContain(NOTE);
    slow.suppliers = null; go();
    const named = '1 unpaid bill of Removed Supplier (₹630.00)';
    await until(() => page().includes(NOTE) && page().includes(named));
    expect(page()).toContain(named);
    expect(page()).not.toContain('bill of Kept Supplier');
  }, 30_000);

  it('says nothing when the supplier list is refused', async () => {
    refuse.suppliers = true;
    await open();
    await until(() => readOf('purchases'));
    await wait(1500);
    expect(page()).not.toContain(NOTE);
  }, 30_000);
});

describe('Dashboard: "You owe" on the desktop app', () => {
  const queued = async (payload) => {
    const outbox = await import('../lib/offline/outbox.js'); outbox.setActiveOwner(T);
    await outbox.enqueue({ table: 'settle_supplier_payment', type: 'rpc', payload: { p_id: 'SUPP-W', p_tenant_id: T, p_supplier_id: 's1', p_amount: 400, p_method: 'CASH', p_date: now.slice(0, 10), ...payload } });
  };
  it('is without a payment that waits to be sent, and without one that was sent and is not on the lists', async () => {
    await open({ agent: 'Mozilla/5.0 Electron/30', before: queued });
    // The amounts can come after the words: wait for the whole line.
    const owed = /500\D.*after \D?400\D*waiting to send/;
    await until(() => owed.test(page()));
    expect(page()).toMatch(owed);
    const outbox = await import('../lib/offline/outbox.js');
    refuse.supplier_payments = true; refuse.purchases = true;
    await act(async () => { for (const o of await outbox.allOps()) await outbox.removeOp(o.opId); });   // sent
    await wait(500);
    await until(() => owed.test(page()));
    expect(page()).toMatch(owed);
  }, 30_000);
});
