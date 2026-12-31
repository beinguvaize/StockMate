import 'fake-indexeddb/auto';
import React from 'react';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { installMiniDom } from '../test/miniDom.js';
import { fakePostgrest } from '../lib/fakePostgrest.testutil.js';

/**
 * The desktop app with nothing saved on the computer yet: a card says no
 * figure, never ₹0, until its list is known. Every hook and the cache run for
 * real; only the server is fake, and each list can be slow or refused.
 */
const T = 'shop-a';
const now = new Date().toISOString();
const row = (o) => ({ tenant_id: T, deleted_at: null, created_at: now, updated_at: now, ...o });
const today = new Date(Date.now() + 5.5 * 3600_000).toISOString().slice(0, 10);
const SHOP = {
  sales: [row({ id: 'S1', date: today, totalAmount: 250, paidAmount: 0, paymentMethod: 'CREDIT', paymentStatus: 'PENDING', shopId: 'C1', customerName: 'Client One', items: [], sale_items: [] })],
  clients: [row({ id: 'C1', name: 'Client One', outstanding_balance: 410 })],
  expenses: [row({ id: 'X1', date: today, amount: 70, category: 'Rent' })],
  purchases: [row({ id: 'p1', date: today, supplier_id: 's1', payment_type: 'CREDIT', total_amount: 900, paid_amount: 0 })],
  suppliers: [row({ id: 's1', name: 'Kept Supplier' })],
  accounts: [row({ id: 'A1', name: 'Cash', type: 'CASH', opening_balance: 5000 })],
  account_transactions: [], purchase_returns: [], supplier_payments: [],
};
const kept = row({ id: 's1', name: 'Kept Supplier' });
const removed = row({ id: 's2', name: 'Removed Supplier', deleted_at: now });
const bill = (id, s, total) => row({ id, supplier_id: s.id, supplier_name: s.name, date: now.slice(0, 10), payment_type: 'CREDIT', total_amount: total, paid_amount: 0 });

let dom; let act; let root; let pg; const slow = {}; const refuse = {};
let answers = false;
const count = (table) => pg.requests.filter((r) => r.table === table).length;
const wait = (ms) => act(async () => { await new Promise((r) => setTimeout(r, ms)); });
const until = async (ok, ms = 15000) => { for (let i = 0; i < ms / 50 && !ok(); i++) await wait(50); };
const page = () => dom.container.textContent.replace(/\s+/g, ' ');
const NOTE = 'not on the suppliers list';

const open = async ({ agent = 'Mozilla/5.0 Chrome/131', before, rows } = {}) => {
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
  pg = fakePostgrest({ ...SHOP, ...rows }, { rpc: {
    get_dashboard_kpis: (_b, db) => ({ today_sales: db.sales.length * 250, today_expenses: db.expenses.length * 70, today_purchases: db.purchases.length * 900, outstanding_collections: db.clients.length * 410 }), get_pl_ranged: () => [{ gross_profit: 0 }],
  } });
  globalThis.fetch = async (...a) => {
    // The server's own figures for today: no answer, unless a test gives one.
    if (!answers && String(a[0]?.url || a[0]).includes('get_dashboard_kpis')) await new Promise(() => {});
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
  answers = false;
  vi.spyOn(console, 'error').mockImplementation(() => {}); vi.spyOn(console, 'warn').mockImplementation(() => {});
});
afterEach(async () => { await act(async () => root.unmount()); dom.cleanup(); vi.unstubAllEnvs(); vi.restoreAllMocks(); });



const DESK = { agent: 'Mozilla/5.0 Electron/30' };
const NAMES = ['Sales today', 'Profit today', 'Expenses today', 'Purchases today', 'Cash balance', 'Owed to you', 'You owe', 'Salary pending', 'Sales this month'];
const tile = (name) => { const t = page(); const a = t.indexOf(name); return t.slice(a + name.length, t.indexOf(NAMES[NAMES.indexOf(name) + 1], a)); };
const CARDS = [
  ['Sales today', 'sales', /₹\s?250/],
  ['Expenses today', 'expenses', /₹\s?70/],
  ['Purchases today', 'purchases', /₹\s?900/],
  ['Owed to you', 'clients', /₹\s?410/],
  ['Cash balance', 'accounts', /₹\s?5,000/],
  ['You owe', 'purchase_returns', /₹\s?900/],
];
const connect = (on) => act(async () => { globalThis.navigator.onLine = on; window.dispatchEvent({ type: on ? 'online' : 'offline' }); });

describe('Dashboard on the desktop app, nothing saved yet', () => {
  // The server's figures answer, except where the card would show them.
  for (const [name, list, figure] of CARDS) {
    it(`${name}: ${list} slow to come, no figure until it is there`, async () => {
      answers = list === 'accounts' || list === 'purchase_returns';
      let go; slow[list] = new Promise((r) => { go = r; });
      await open(DESK);
      for (let i = 0; i < 30; i += 1) { await wait(50); expect(tile(name)).not.toMatch(/₹\s?\d/); }
      slow[list] = null; go();
      await until(() => figure.test(tile(name)));
      expect(tile(name)).toMatch(figure);
    }, 30_000);

    it(`${name}: ${list} refused, said with Try again and read again once when the internet is back`, async () => {
      answers = list === 'accounts' || list === 'purchase_returns';
      refuse[list] = true;
      await open(DESK);
      await until(() => /could not|did not load|needs internet/i.test(tile(name)));
      expect(tile(name)).toMatch(/could not|did not load/i);
      expect(tile(name)).toMatch(/Try again|Retry/);
      expect(tile(name)).not.toMatch(/₹\s?\d/);
      await wait(1500);
      refuse[list] = false;
      const full = () => pg.requests.filter((r) => r.table === list && r.url.includes('order=')).length;
      const good = full();
      await connect(false); await wait(100); await connect(true);
      await until(() => figure.test(tile(name)));
      await wait(1500);
      expect(tile(name)).toMatch(figure);
      // As many reads as opening the page makes of this list, no more.
      expect(full() - good).toBe(1);
    }, 40_000);
  }

  it('the internet comes back and nothing had failed: nothing is asked', async () => {
    answers = true;
    await open(DESK);
    await until(() => CARDS.every(([name, , figure]) => figure.test(tile(name))));
    await wait(1500);
    const before = pg.requests.length;
    await connect(false); await wait(100); await connect(true);
    await wait(1500);
    expect(pg.requests.slice(before).map((r) => r.table)).toEqual([]);
  }, 30_000);

  it('the server says there are none: 0', async () => {
    answers = true;
    await open({ ...DESK, rows: { sales: [], clients: [], expenses: [], purchases: [], suppliers: [] , accounts: [] } });
    for (const name of ['Sales today', 'Expenses today', 'Purchases today', 'Owed to you', 'Cash balance', 'You owe']) {
      await until(() => /₹\s?0/.test(tile(name)));
      expect(tile(name)).toMatch(/₹\s?0/);
    }
  }, 30_000);
});
