import 'fake-indexeddb/auto';
import React from 'react';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { installMiniDom } from '../test/miniDom.js';
import { fakePostgrest } from '../lib/fakePostgrest.testutil.js';

/**
 * A local-first web shop opens the Dashboard offline with nothing in this
 * device's copy, then the internet comes back with the page left open. The real
 * hooks, cache and read lane run; only the server and the charts are fake.
 */
const T = 'shop-a';
const today = new Date(Date.now() + 5.5 * 3600_000).toISOString().slice(0, 10);
const row = (o) => ({ tenant_id: T, deleted_at: null, created_at: `${today}T01:00:00Z`, updated_at: `${today}T01:00:00Z`, ...o });
const SHOP = {
  sales: [row({ id: 'S1', date: today, totalAmount: '250', paidAmount: '0', paymentMethod: 'CREDIT', paymentStatus: 'PENDING', shopId: 'C1', customerName: 'Client One', items: [], sale_items: [] })],
  clients: [row({ id: 'C1', name: 'Client One', outstanding_balance: '250' })],
  products: [row({ id: 'P1', name: 'Item One', stock: '50', product_type: 'STANDARD' })],
  employees: [row({ id: 'E1', name: 'Staff A' })],
  users: [row({ id: 'u1', name: 'Owner' })],
  routes: [row({ id: 'R1', status: 'ACTIVE', date: today })],
};
const NONE = Object.fromEntries(['sales', 'clients', 'products', 'employees', 'users', 'routes', 'invoices', 'sales_returns', 'product_categories',
  'inventory_balances', 'inventory_locations', 'expenses', 'purchases', 'movement_log', 'product_batches', 'banners', 'settings'].map((t) => [t, []]));

let dom; let act; let root; let pg; let pushOnline; let failRows; let latency; let rowsAsked;

const wait = (ms) => act(async () => { await new Promise((r) => setTimeout(r, ms)); });
const until = async (ok, ms = 4000) => { for (let i = 0; i < ms / 50 && !ok(); i++) await wait(50); };   // eslint-disable-line no-await-in-loop
const page = () => dom.container.textContent.replace(/\s+/g, ' ');

const connect = (on) => act(async () => {
  globalThis.navigator.onLine = on;
  pushOnline?.(on);
  if (on) window.dispatchEvent({ type: 'online' });
});

const open = async (rows, { online = false } = {}) => {
  vi.resetModules();
  globalThis.indexedDB = new IDBFactory();   // a new browser: nothing saved
  dom = installMiniDom();
  Object.defineProperty(globalThis, 'navigator', { value: { userAgent: 'Mozilla/5.0 Chrome/131', onLine: online, language: 'en' }, configurable: true, writable: true });
  localStorage.setItem('sm-auth-token', JSON.stringify({
    access_token: 't', refresh_token: 'r', token_type: 'bearer', expires_in: 3600, expires_at: Math.floor(Date.now() / 1000) + 86400, user: { id: 'u1', aud: 'authenticated' },
  }));
  globalThis.matchMedia = () => ({ matches: true, addListener() {}, removeListener() {}, addEventListener() {}, removeEventListener() {} });
  vi.stubEnv('VITE_SUPABASE_URL', 'https://fake.supabase.co'); vi.stubEnv('VITE_SUPABASE_ANON_KEY', 'anon');
  pg = fakePostgrest({ ...NONE, ...rows }, {
    latencyMs: 20,
    rpc: {
      get_dashboard_kpis: (_b, db) => ({ today_sales: db.sales.length * 250, today_expenses: 0, today_purchases: 0, outstanding_collections: db.clients.length * 250, total_products: db.products.length, low_stock_items: 0, active_trips: db.routes.length }),
      get_account_balances: () => ({ source: 'accounts', cash_balance: 0 }),
      get_supplier_owed: () => ({ total: 0, count: 0, owing: [] }),
      get_pl_ranged: () => [{ gross_profit: 0 }],
    },
    other: { '/functions/v1/payroll-run': () => ({ run: null }) },
  });
  globalThis.fetch = async (...a) => {
    const net = () => { if (!globalThis.navigator.onLine) throw new TypeError('Failed to fetch'); };
    net();
    const url = String(a[0]?.url || a[0]);
    const list = url.includes('offset=0') || url.includes('id=in.');
    if (latency && list) await new Promise((r) => setTimeout(r, latency));
    net();
    // The second step of the sales read: the bills themselves, by id.
    if (failRows && url.includes('/sales?') && url.includes('id=in.')) { rowsAsked += 1; return new Response('{"message":"boom"}', { status: 500 }); }
    return pg.fetch(...a);
  };
  globalThis.React = React;
  vi.doMock('../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: T, currentTenant: { id: T }, businessProfile: { currencySymbol: '₹' } }) }));
  vi.doMock('../context/AuthContext', () => ({ useAuth: () => ({ currentUser: { id: 'u1', roles: ['TENANT_ADMIN'] }, isOwner: true }) }));
  vi.doMock('../context/NotificationContext', () => ({ useNotifications: () => ({ addNotification: () => {}, notifications: [] }) }));
  vi.doMock('../context/OfflineContext', () => ({
    useOffline: () => {
      const [online, set] = React.useState(globalThis.navigator.onLine);
      React.useEffect(() => { const f = pushOnline; pushOnline = (v) => { f?.(v); set(v); }; }, []);
      return { online };
    },
  }));
  vi.doMock('../lib/realtime', () => ({ realtimeEnabled: () => false, default: () => false, LIVE_SURFACES: [] }));
  vi.doMock('../components/AppLayout', () => ({ DashboardQuickActions: () => null }));
  vi.doMock('../components/BannerCarousel', () => ({ default: () => null }));
  vi.doMock('../components/ExpiryAlertCard', () => ({ default: () => null }));
  vi.doMock('../components/backup/FreshBackupNotice', () => ({ default: () => null }));
  vi.doMock('recharts', () => Object.fromEntries(['ResponsiveContainer', 'BarChart', 'AreaChart', 'LineChart', 'Bar', 'Area', 'Line', 'XAxis', 'YAxis', 'CartesianGrid', 'Tooltip'].map((k) => [k, () => null])));

  const mode = await import('../lib/offline/mode.js');
  mode.configureLocalFirst(T);
  expect(mode.localFirstEnabled()).toBe(true);
  ({ act } = await import('react'));
  const { createRoot } = await import('react-dom/client');
  const { MemoryRouter } = await import('react-router-dom');
  const { default: Dashboard } = await import('./Dashboard.jsx');
  root = createRoot(dom.container);
  await act(async () => { root.render(<MemoryRouter><Dashboard /></MemoryRouter>); });
};

beforeEach(() => { pushOnline = null; failRows = false; latency = 0; rowsAsked = 0; vi.spyOn(console, 'error').mockImplementation(() => {}); vi.spyOn(console, 'warn').mockImplementation(() => {}); });
afterEach(async () => { await act(async () => root.unmount()); dom.cleanup(); vi.unstubAllEnvs(); vi.restoreAllMocks(); });

/** The "Try again" nearest to this sentence. */
const tryAgain = (sentence) => {
  const holds = (n) => (n.textContent || '').includes(sentence);
  let box = dom.container;
  for (let next = box; next; next = [...(box.childNodes || [])].find((c) => holds(c) && c.textContent.includes('Try again'))) box = next;
  const find = (n) => (n.textContent === 'Try again' && Object.keys(n).some((k) => k.startsWith('__reactProps') && n[k].onClick) ? n
    : [...(n.childNodes || [])].map(find).find(Boolean));
  const el = find(box);
  return () => el[Object.keys(el).find((k) => k.startsWith('__reactProps'))].onClick({});
};

const CLAIMS = ['No sales yet this month', 'Nobody owes you money', 'Nothing to reorder', 'no routes yet'];

describe('opened offline with nothing on this device, then the internet comes back', () => {
  it('a shop with sales: says it could not update, then reads and shows them by itself', async () => {
    await open(SHOP);
    await until(() => page().includes('Clients could not be updated'));
    // The Operations card starts after the figures (8 s when they cannot answer).
    await until(() => page().includes('Routes could not be updated'), 10_000);
    for (const c of CLAIMS) expect(page()).not.toContain(c);
    expect(page()).toContain('Sales could not be updated');
    expect(page()).toContain('Routes could not be updated');
    expect(page()).not.toMatch(/Sales this month.{0,40}Loading/);
    await connect(true);
    await until(() => page().includes('Client One') && page().includes('1 routes in all') && !page().includes('Loading'));
    expect(page()).toContain('Client One');
    expect(page()).toContain('1 routes in all');
    expect(page()).not.toContain('could not be updated');
    expect(page()).not.toContain('Loading');
    expect(page()).not.toContain('could not update');
  }, 25_000);

  it('an empty shop: ends on what the server said, never stuck on Loading', async () => {
    await open({});
    await until(() => page().includes('Clients could not be updated'));
    await until(() => page().includes('Routes could not be updated'), 10_000);
    await connect(true);
    await until(() => CLAIMS.every((c) => page().includes(c)) && !page().includes('Loading'));
    for (const c of CLAIMS) expect(page()).toContain(c);
    expect(page()).not.toContain('could not be updated');
    expect(page()).not.toContain('Loading');
  }, 25_000);
});

describe('a list read in two steps, bill ids then bills', () => {
  it('ids arrive, bills fail: "Try again" never turns it into "no sales"', async () => {
    failRows = true;
    await open(SHOP, { online: true });
    await until(() => page().includes('Sales could not be updated'), 14_000);
    expect(page()).toContain('Sales could not be updated');
    for (let i = 0; i < 2; i++) {
      const before = rowsAsked;
      await act(async () => tryAgain('Sales could not be updated')());   // eslint-disable-line no-await-in-loop
      await until(() => rowsAsked > before);                             // eslint-disable-line no-await-in-loop
      await wait(500);                                                   // eslint-disable-line no-await-in-loop
      expect(rowsAsked).toBeGreaterThan(before);
      expect(page()).not.toContain('No sales yet this month');
      expect(page()).toContain('Sales could not be updated');
    }
    failRows = false;
    await act(async () => tryAgain('Sales could not be updated')());
    await until(() => !page().includes('Sales could not be updated') && !page().includes('Loading'));
    expect(page()).not.toContain('could not be updated');
    expect(page()).not.toContain('No sales yet this month');
  }, 40_000);

  it('a connection that comes and goes: never "no sales", and the next reconnect reads them', async () => {
    latency = 400;
    await open(SHOP);
    await until(() => page().includes('Sales could not be updated'));
    let on = false; let said = false;
    for (let i = 0; i < 10; i++) {
      on = !on;
      await connect(on); await wait(150);     // eslint-disable-line no-await-in-loop
      said = said || page().includes('No sales yet this month');
    }
    failRows = true;                            // the bills still cannot be read
    await connect(true); await wait(2500);
    said = said || page().includes('No sales yet this month');
    expect(said).toBe(false);
    failRows = false;
    await connect(false); await connect(true);
    await until(() => page().includes('Client One') && !page().includes('Loading') && !page().includes('could not be updated'), 8000);
    expect(page()).not.toContain('could not be updated');
    expect(page()).not.toContain('Loading');
    expect(page()).not.toContain('No sales yet this month');
  }, 30_000);
});

it('ten clicks on the salary card\'s "Try again" send one request at a time', async () => {
  await open(SHOP, { online: true });
  await until(() => page().includes('Salary dues could not be loaded'), 10_000);
  const sent = () => pg.requests.filter((r) => r.url.includes('payroll-run')).length;
  const before = sent();
  const click = tryAgain('Salary dues could not be loaded');
  await act(async () => { for (let i = 0; i < 10; i++) click(); });
  await wait(300);
  expect(sent() - before).toBe(1);
  await act(async () => tryAgain('Salary dues could not be loaded')());
  await wait(300);
  expect(sent() - before).toBe(2);
}, 25_000);
