import React from 'react';
import { describe, it, expect, vi, beforeAll, afterAll } from 'vitest';
import { installMiniDom } from '../test/miniDom.js';
import { fakePostgrest } from '../lib/fakePostgrest.testutil.js';
import { supplierOwedSummary } from '../lib/supplierOwed.js';
import { normalizeNumericRows } from '../lib/numeric.js';

/**
 * The Dashboard, mounted for real on a fake server.
 *
 * Every data hook runs exactly as in the app: its effects fire, it asks the
 * (fake) PostgREST for its rows through the real supabase-js client, and the
 * page computes its figures from what came back. Then two things are pinned:
 *
 *   1. EVERY figure on the page -- the tiles, the lists, the numbers each chart
 *      is handed -- as one snapshot. A refactor of how the page loads its data
 *      must leave this byte-for-byte unchanged for the same data.
 *   2. The requests the page made on open, counted.
 *
 * Only presentation is stubbed: recharts (it needs layout) prints the data it
 * was given instead of drawing it, and the quick-action nav is left out.
 */

const T = 'shop-a';
const NOW = new Date('2026-11-29T12:00:00+05:30');   // a Sunday, midday in the shop
const day = (n) => new Date(NOW.getTime() - n * 86400000).toISOString().slice(0, 10);
const ts = (n, h = 10) => `${day(n)}T0${h % 10}:00:00+05:30`;

const sales = [];
for (let n = 0; n < 75; n++) {
  for (let k = 0; k < 3; k++) {
    const id = `SAL-${n}-${k}`;
    const credit = (n + k) % 4 === 0;
    sales.push({
      id, tenant_id: T, date: day(n), created_at: ts(n, k + 1), updated_at: ts(n, k + 1), deleted_at: null,
      totalAmount: String(100 + n * 7 + k * 13), subtotal: null, tax: '0', discount: '0',
      totalCogs: String(60 + n * 4 + k * 5), paidAmount: credit ? '0' : String(100 + n * 7 + k * 13),
      paymentMethod: credit ? 'CREDIT' : 'CASH', paymentStatus: credit ? 'PENDING' : 'PAID',
      shopId: credit ? `C${(n % 5) + 1}` : null, customerName: credit ? `Client ${(n % 5) + 1}` : null,
      invoice_id: credit ? `INV-${id}` : null, voided_at: n === 3 && k === 1 ? ts(3) : null,
      items: [{ id: `P${(n + k) % 8}`, quantity: 1 + (k % 2), name: `Item ${(n + k) % 8}`, rate: 50 }],
      sale_items: [{ line_no: 1, product_id: `P${(n + k) % 8}`, product_name: `Item ${(n + k) % 8}`, quantity: 1 + (k % 2), rate: 50 }],
    });
  }
}
// Bills that must NOT be summed (voided, cancelled) and one that must land on
// today although its text says yesterday: 2026-11-28T19:00Z is 00:30 on the
// 29th in India. Charts and tiles must agree on all three.
sales.push(
  { ...sales[0], id: 'SAL-VOID', totalAmount: '500', paidAmount: '500', paymentMethod: 'CASH', paymentStatus: 'PAID', shopId: null, customerName: null, invoice_id: null, voided_at: ts(0, 4) },
  { ...sales[0], id: 'SAL-CANC', totalAmount: '700', paidAmount: '700', paymentMethod: 'CASH', paymentStatus: 'PAID', shopId: null, customerName: null, invoice_id: null, status: 'CANCELLED' },
  { ...sales[0], id: 'SAL-ZONED', date: '2026-11-28T19:00:00.000Z', created_at: '2026-11-28T19:00:00.000Z', updated_at: '2026-11-28T19:00:00.000Z',
    totalAmount: '90', paidAmount: '90', paymentMethod: 'CASH', paymentStatus: 'PAID', shopId: null, customerName: null, invoice_id: null },
);
// Today's countable bills: SAL-0-0 100 (credit), SAL-0-1 113, SAL-0-2 126,
// SAL-ZONED 90 = 429. The fixed server (20261230) returns exactly this.
const TODAY_SALES = 429;
const clients = [1, 2, 3, 4, 5].map((i) => ({
  id: `C${i}`, tenant_id: T, name: `Client ${i}`, outstanding_balance: String(i * 1250), deleted_at: null, updated_at: ts(10),
}));
const invoices = sales.filter((s) => s.invoice_id).map((s) => ({
  id: s.invoice_id, tenant_id: T, sale_id: s.id, client_id: s.shopId, grand_total: s.totalAmount, paid_amount: '0',
  created_at: s.created_at, updated_at: s.updated_at, deleted_at: null, delivery_required: false, delivery_status: null, items: [],
}));
const suppliers = [1, 2, 3].map((i) => ({ id: `V${i}`, tenant_id: T, name: `Supplier ${i}`, deleted_at: null, opening_balance: '0' }));
const purchases = Array.from({ length: 30 }, (_, n) => ({
  id: `PUR-${n}`, tenant_id: T, supplier_id: `V${(n % 3) + 1}`, date: day(n * 2), created_at: ts(n * 2), deleted_at: null,
  total_amount: String(800 + n * 25), paid_amount: String(n % 2 ? 800 + n * 25 : 300), payment_type: n % 2 ? 'CASH' : 'CREDIT',
}));
const supplierPayments = [{ id: 'SP1', tenant_id: T, supplier_id: 'V1', supplier_name: 'Supplier 1', amount: '400', payment_method: 'CASH', date: day(5), purchase_id: null, deleted_at: null, created_at: ts(5) }];
const purchaseReturns = [{ id: 'PR1', tenant_id: T, supplier_id: 'V2', total_amount: '150', date: day(6), created_at: ts(6), deleted_at: null }];
const expenses = Array.from({ length: 40 }, (_, n) => ({
  id: `E${n}`, tenant_id: T, date: day(n), amount: String(40 + n * 3), category: ['Rent', 'Petrol', 'Food', 'Other'][n % 4],
  payment_method: 'CASH', deleted_at: null, created_at: ts(n),
}));
const products = Array.from({ length: 8 }, (_, i) => ({
  id: `P${i}`, tenant_id: T, name: `Item ${i}`, stock: String(i * 3), reorder_level: 5, deleted_at: null, type: 'GOODS', sellingPrice: '50', costPrice: '30',
  updated_at: ts(20),
}));
const balances = products.map((p, i) => ({ id: `B${i}`, tenant_id: T, product_id: p.id, location_id: 'L1', quantity: String(i * 3), updated_at: ts(20) }));
const accounts = [{ id: 'A1', tenant_id: T, name: 'Cash', type: 'CASH', opening_balance: '1000', created_at: ts(80), deleted_at: null }];
const accountTxns = Array.from({ length: 20 }, (_, n) => ({ id: `AT${n}`, tenant_id: T, account_id: 'A1', amount: String(100 + n), type: n % 3 ? 'IN' : 'OUT', date: day(n) }));
const routes = [{ id: 'R1', tenant_id: T, status: 'COMPLETED', date: day(1) }, { id: 'R2', tenant_id: T, status: 'ACTIVE', date: day(0) }];
const movementLog = Array.from({ length: 12 }, (_, n) => ({ id: `M${n}`, tenant_id: T, type: n % 2 ? 'OUT' : 'IN', quantity: String(n + 1), date: day(n), deleted_at: null }));
const employees = [{ id: 'EMP1', tenant_id: T, name: 'Staff A', salary: '12000', status: 'ACTIVE', deleted_at: null }];
const users = [{ id: 'u1', tenant_id: T, name: 'Owner', deleted_at: null }, { id: 'u2', tenant_id: T, name: 'Cashier', deleted_at: null }];
const batches = [{ id: 'PB1', tenant_id: T, expiry_date: day(-10), qty_remaining: '4', unit_cost: '25' }];

const pg = fakePostgrest({
  sales, clients, invoices, sales_returns: [], suppliers, purchases, supplier_payments: supplierPayments,
  purchase_returns: purchaseReturns, expenses, day_book: [], client_payments: [], recurring_expense_templates: [],
  settings: [], products, product_categories: [], inventory_balances: balances, inventory_locations: [{ id: 'L1', tenant_id: T, name: 'Main', deleted_at: null, updated_at: ts(30) }],
  accounts, account_transactions: accountTxns, routes, movement_log: movementLog, vehicles: [], route_stops: [],
  employees, users, product_batches: batches, banners: [], shop_backups: [],
}, {
  rpc: {
    get_dashboard_kpis: () => ({
      today_sales: TODAY_SALES, today_expenses: 40, today_purchases: 800, outstanding_collections: 18750,
      total_products: 8, low_stock_items: 2, active_trips: 1,
    }),
    // The two server balances (20270103_dashboard_balance_reads). The fake
    // answers with what the browser used to work out from the same rows
    // (useAccounts.balances, lib/supplierOwed), so the figures on the page
    // must come out byte-for-byte as before.
    get_account_balances: (b, db) => {
      const acc = db.accounts.filter((a) => a.tenant_id === b.p_tenant_id && !a.deleted_at);
      const bal = Object.fromEntries(acc.map((a) => [a.id, Number(a.opening_balance) || 0]));
      db.account_transactions.filter((t) => t.tenant_id === b.p_tenant_id).forEach((t) => {
        if (bal[t.account_id] === undefined) return;
        bal[t.account_id] += (t.direction === 'IN' ? 1 : -1) * (Number(t.amount) || 0);
      });
      return { account_count: acc.length, source: 'accounts', cash_balance: acc.filter((a) => a.type !== 'LOAN').reduce((s, a) => s + bal[a.id], 0) };
    },
    get_supplier_owed: (b, db) => {
      const mine = (t) => db[t].filter((r) => r.tenant_id === b.p_tenant_id && !r.deleted_at);
      const o = supplierOwedSummary(mine('suppliers'), {
        purchases: normalizeNumericRows(mine('purchases'), ['total_amount', 'paid_amount']),
        purchaseReturns: normalizeNumericRows(mine('purchase_returns'), ['total_amount']),
        supplierPayments: mine('supplier_payments'),
      });
      return { total: o.total, advance: o.advance, count: o.count, owing: o.owing };
    },
    get_pl_ranged: (b) => ([{ revenue_net: 1000, cogs: 600, gross_profit: b.p_from === b.p_to ? 401 : 4021, net_profit: 300, expenses: 40 }]),
    // The phone's change probe (20261202_phone_resume_sync), as the server
    // answers it: per key, rows with updated_at past the watermark.
    phone_sync_probe: (b, db) => {
      const t = {};
      for (const [k, v] of Object.entries(b.p_since || {})) {
        const table = typeof v === 'object' ? v.t : k;
        const since = Date.parse(typeof v === 'object' ? v.s : v);
        const mine = (db[table] || []).filter((r) => r.tenant_id === b.p_tenant_id);
        t[k] = { c: mine.filter((r) => r.updated_at && Date.parse(r.updated_at) > since).length, m: null };
      }
      return { v: 2, now: new Date().toISOString(), restored_at: null, t };
    },
  },
  other: {
    '/functions/v1/payroll-run': () => ({ run: null }),
  },
  // Every answer takes a moment, as on the wire: hooks mounting together
  // are in flight together.
  latencyMs: 40,
});

let dom;
let container;
let act;
let root;
let Dashboard;
let MemoryRouter;

beforeAll(async () => {
  vi.useFakeTimers({ toFake: ['Date'] });
  vi.setSystemTime(NOW);
  dom = installMiniDom();
  container = dom.container;
  // Reduced motion: figures show their final value at once (CountUp).
  globalThis.matchMedia = (q) => ({ matches: String(q).includes('reduce'), addListener() {}, removeListener() {}, addEventListener() {}, removeEventListener() {} });
  localStorage.setItem('sm-auth-token', JSON.stringify({
    access_token: 'test-token', refresh_token: 'r', token_type: 'bearer', expires_in: 3600,
    expires_at: Math.floor(NOW.getTime() / 1000) + 10 * 365 * 86400, user: { id: 'u1', aud: 'authenticated' },
  }));
  vi.stubEnv('VITE_SUPABASE_URL', 'https://fake.supabase.co');
  vi.stubEnv('VITE_SUPABASE_ANON_KEY', 'anon');
  globalThis.fetch = pg.fetch;
  globalThis.React = React;

  vi.doMock('../context/TenantContext', () => ({
    useTenant: () => ({ currentTenantId: T, currentTenant: { id: T, name: 'Shop A', plan: 'PRO' }, businessProfile: { currencySymbol: '₹', gst_no: 'X', state: 'KA' } }),
  }));
  vi.doMock('../context/AuthContext', () => ({ useAuth: () => ({ currentUser: { id: 'u1', roles: ['TENANT_ADMIN'] }, isOwner: true }) }));
  vi.doMock('../context/NotificationContext', () => ({ useNotifications: () => ({ addNotification: () => {}, notifications: [] }) }));
  vi.doMock('../lib/realtime', () => ({ realtimeEnabled: () => false, default: () => false, LIVE_SURFACES: [] }));
  vi.doMock('../components/AppLayout', () => ({ DashboardQuickActions: () => null }));
  vi.doMock('recharts', () => {
    const show = (name) => function Chart(props) {
      return React.createElement('pre', null, `[${name} ${JSON.stringify(props.data ?? null)}]`);
    };
    const pass = ({ children }) => React.createElement(React.Fragment, null, children);
    const none = () => null;
    return {
      ResponsiveContainer: pass, BarChart: show('BarChart'), AreaChart: show('AreaChart'), LineChart: show('LineChart'),
      PieChart: show('PieChart'), Pie: show('Pie'), Bar: none, Area: none, Line: none, XAxis: none, YAxis: none,
      CartesianGrid: none, Tooltip: none, Legend: none, Cell: none,
    };
  });

  ({ act } = await import('react'));
  const { createRoot } = await import('react-dom/client');
  ({ MemoryRouter } = await import('react-router-dom'));
  ({ default: Dashboard } = await import('./Dashboard.jsx'));
  root = createRoot(container);
});

afterAll(() => {
  try { act(() => root?.unmount()); } catch (_) { /* already gone */ }
  dom?.cleanup();
  vi.unstubAllEnvs();
  vi.useRealTimers();
});

/** Let every effect, request and re-render finish: until the wire goes quiet. */
async function settle() {
  let last = -1; let quiet = 0;
  for (let i = 0; i < 200 && quiet < 4; i++) {
    // eslint-disable-next-line no-await-in-loop
    await act(async () => { await new Promise((r) => setTimeout(r, 25)); });
    if (pg.requests.length === last) quiet += 1; else { quiet = 0; last = pg.requests.length; }
  }
}

const figures = () => container.textContent.replace(/\s+/g, ' ').trim();
const describeRequest = (r) => {
  const p = r.entries.filter(([k]) => k !== 'select').map(([k, v]) => `${k}=${v}`).sort().join('&');
  return `${r.method} ${r.table}${p ? `?${p}` : ''}`;
};

describe('Dashboard on open', () => {
  it('shows exactly these figures, from these requests', async () => {
    await act(async () => { root.render(<MemoryRouter><Dashboard /></MemoryRouter>); });
    await settle();

    const text = figures();
    // Sanity: the page really rendered from the data, not from empty lists.
    expect(text).toContain('Sales today');
    expect(text).toContain('Client 5');
    expect(text).toContain('[BarChart');
    expect(text).toMatchSnapshot('every figure on the Dashboard');

    // A tile and a chart for the same day agree: the Sales tile (server
    // figure), the last day of "Money in and out" and of the 14-day chart.
    const chart = (name) => [...text.matchAll(new RegExp(`\\[${name} (\\[.*?\\])\\]`, 'g'))].map((m) => JSON.parse(m[1]));
    expect(text).toContain(`Sales today₹${TODAY_SALES.toLocaleString('en-IN')}`);
    expect(chart('LineChart')[0].at(-1).income).toBe(TODAY_SALES);
    const fourteen = chart('BarChart').find((rows) => rows[0] && 'cash' in rows[0]);
    expect(fourteen.at(-1).total).toBe(TODAY_SALES);
    const week = chart('BarChart').find((rows) => rows[0] && 'prev' in rows[0]);
    expect(week.find((r) => r.name === 'Sun').value).toBe(TODAY_SALES);   // 29 Nov 2026 is a Sunday
    const month = chart('AreaChart')[0];
    expect(month.find((r) => r.date === '29').thisMonth).toBe(TODAY_SALES);
    // The voided and cancelled bills are still listed, marked, never summed.
    expect(text).toContain('Sale to Walk-in · voided');
    expect(text).toContain('Sale to Walk-in · cancelled');

    const reqs = pg.requests.map(describeRequest);
    // eslint-disable-next-line no-console
    console.log(`[dashboard] ${reqs.length} requests on open:\n  ${reqs.join('\n  ')}`);
    expect(reqs).toMatchSnapshot('requests on open');
    // 48 before the Dashboard request work (commit b6669209, same data and
    // latency; 49 with instant answers, payroll-run timing); 28 after it.
    // 24 with the start-up load work (web-fast-load): the whole-table
    // purchases, purchase_returns, supplier_payments, suppliers, expenses,
    // day_book, accounts and account_transactions reads and the purchases
    // tax probe are gone; in their place the period's expenses and purchases
    // (windowed), the 10 newest expenses, and the two balance RPCs. The
    // three expiry reads are one. Fewer requests, and far fewer rows.
    // 26: two narrow reads behind the first figures say which unpaid bills
    // belong to no listed supplier (supplier ids and names, and only those
    // bills' rows).
    expect(reqs).toHaveLength(26);
    // None of the whole-business reads is made.
    for (const gone of ['GET account_transactions', 'GET accounts', 'GET supplier_payments', 'GET purchase_returns', 'GET day_book', 'GET suppliers?deleted_at']) {
      expect(reqs.some((r) => r.startsWith(gone))).toBe(false);
    }
    expect(reqs.filter((r) => r.startsWith('GET product_batches'))).toHaveLength(1);
    // Nothing is asked twice.
    expect(new Set(reqs).size).toBe(reqs.length);
    // The figures at the top are asked before any whole list (lib/readLane).
    const firstList = reqs.findIndex((r) => /offset=0/.test(r) && !/&or=/.test(r));
    for (const rpc of ['get_dashboard_kpis', 'get_pl_ranged', 'get_account_balances', 'get_supplier_owed']) {
      const i = reqs.indexOf(`POST rpc/${rpc}`);
      expect(i).toBeGreaterThanOrEqual(0);
      expect(i).toBeLessThan(firstList);
    }
  });
});

/**
 * Landing on the Dashboard, then opening Inventory, then coming back to the
 * tab after a minute away: counted without the shared read store (the old
 * path, which is what an unset scope still runs) and with it.
 */
describe('Dashboard, then Inventory, then back to the tab', () => {
  it('asks the server less with the shared store, for the same screens', async () => {
    const { syncReadScope } = await import('../lib/readStore.js');
    const { __resetDashboardKpis } = await import('../hooks/useDashboardKpis.js');
    // The Inventory page's own reads, mounted as the page mounts them (the page
    // itself needs <select> layout miniDom does not have): its data hook, its
    // price lists, and the last purchase rates (pages/inventory/index.jsx).
    const { useInventory } = await import('../hooks/useInventory.js');
    const { useOrders } = await import('../hooks/useOrders.js');
    const { readLastBuyRates } = await import('../lib/lastBuyRates.js');
    const { supabase } = await import('../lib/supabase.js');
    const Inventory = () => {
      useInventory(T);
      useOrders(T, { orders: false });
      React.useEffect(() => { readLastBuyRates(supabase, T); }, []);
      return null;
    };
    const list = () => pg.requests.map(describeRequest);
    let clock = NOW.getTime();

    const run = async (scoped) => {
      await act(async () => { root.render(null); });
      syncReadScope(null, null);                       // nothing held
      if (scoped) syncReadScope('u1', T);
      __resetDashboardKpis();                          // a first open, not a quick return
      pg.reset();
      await act(async () => { root.render(<MemoryRouter><Dashboard /></MemoryRouter>); });
      await settle();
      const dashboard = list();
      pg.reset();
      await act(async () => { root.render(<MemoryRouter><Inventory /></MemoryRouter>); });
      await settle();
      const inventory = list();
      // Away for a minute and a half, then back.
      pg.reset();
      document.visibilityState = 'hidden';
      document.dispatchEvent({ type: 'visibilitychange' });
      clock += 90_000;
      vi.setSystemTime(new Date(clock));
      document.visibilityState = 'visible';
      document.dispatchEvent({ type: 'visibilitychange' });
      await settle();
      const refocus = list();
      // And once more: a quiet return after the lists were checked once.
      pg.reset();
      document.visibilityState = 'hidden';
      document.dispatchEvent({ type: 'visibilitychange' });
      clock += 90_000;
      vi.setSystemTime(new Date(clock));
      document.visibilityState = 'visible';
      document.dispatchEvent({ type: 'visibilitychange' });
      await settle();
      const refocusAgain = list();
      return { dashboard, inventory, refocus, refocusAgain };
    };

    const before = await run(false);
    const after = await run(true);
    console.log(`[requests] dashboard ${before.dashboard.length} -> ${after.dashboard.length}; `
      + `then Inventory ${before.inventory.length} -> ${after.inventory.length}; `
      + `back to the tab ${before.refocus.length} -> ${after.refocus.length}, `
      + `again ${before.refocusAgain.length} -> ${after.refocusAgain.length}\n`
      + `  Inventory after:\n    ${after.inventory.join('\n    ')}\n  refocus after:\n    ${after.refocus.join('\n    ')}\n  again after:\n    ${after.refocusAgain.join('\n    ')}`);

    // Landing on the Dashboard is unchanged: nothing is held yet. (The expiry
    // read is kept for a while per shop by lib/expiryAtRisk; the first run
    // here still had it from the test above.)
    const noExpiry = (xs) => xs.filter((r) => !r.startsWith('GET product_batches?expiry_date'));
    // Compared as sets: the page's figures go first and the lists follow in turn
    // (lib/readLane), so the order depends on when the figures answered.
    expect(noExpiry(after.dashboard).sort()).toEqual(noExpiry(before.dashboard).sort());
    expect(after.dashboard).toHaveLength(26);
    // Opening Inventory reuses products, balances, locations and categories
    // the Dashboard just read: none of those four is asked again.
    for (const t of ['GET products?', 'GET inventory_balances?', 'GET inventory_locations?', 'GET product_categories?']) {
      expect(before.inventory.some((r) => r.startsWith(t))).toBe(true);
      expect(after.inventory.some((r) => r.startsWith(t))).toBe(false);
    }
    expect(after.inventory.length).toBeLessThan(before.inventory.length);
    // Back to the tab: one change check for every list it covers, then only
    // the lists that moved. The first return after a full read re-reads the
    // newest rows once (the watermark comes from the rows); a quiet return
    // after that reads nothing the probe covers.
    expect(after.refocus.filter((r) => r === 'POST rpc/phone_sync_probe')).toHaveLength(1);
    expect(after.refocusAgain.filter((r) => r === 'POST rpc/phone_sync_probe')).toHaveLength(1);
    for (const t of ['GET products?', 'GET inventory_balances?', 'GET inventory_locations?']) {
      expect(before.refocusAgain.some((r) => r.startsWith(t))).toBe(true);
      expect(after.refocusAgain.some((r) => r.startsWith(t))).toBe(false);
    }
    expect(after.refocusAgain.length).toBeLessThan(before.refocusAgain.length);
    expect({ before, after }).toMatchSnapshot('requests: dashboard, inventory, refocus');
    await act(async () => { root.render(null); });
    syncReadScope(null, null);
    await settle();
  });
});
