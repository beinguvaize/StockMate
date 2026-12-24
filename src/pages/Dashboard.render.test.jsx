import React from 'react';
import { describe, it, expect, vi, beforeEach } from 'vitest';
import { renderToStaticMarkup } from 'react-dom/server';
import { MemoryRouter } from 'react-router-dom';

/**
 * Smoke test: the Dashboard renders its two states (running shop, new shop)
 * and its failure states, with every data hook stubbed. This is what catches
 * a misspelt variable in the page before a shopkeeper does; the figures
 * themselves are tested in lib/dashboardFigures, topSelling and supplierOwed.
 */

const state = {};
const ok = (extra = {}) => ({ loading: false, error: null, refetch: () => {}, ...extra });

vi.mock('../lib/supabase', () => ({ supabase: { channel: () => ({ on() { return this; }, subscribe() { return this; } }), removeChannel: () => {} }, invalidateRequestShare: () => {} }));
vi.mock('../lib/realtime', () => ({ realtimeEnabled: () => false }));
vi.mock('../lib/offline/hookAdapter', () => ({ isElectron: () => !!state.desk }));
// The desktop shell (Electron or Tauri), or a local-first web shop: re-read
// on Sync now. Any other browser: re-read on the top bar's Refresh now.
vi.mock('../lib/offline/mode', async () => ({
  ...(await vi.importActual('../lib/offline/mode.js')),
  isDesktopShell: () => !!state.shell,
  showsSyncControl: () => !!state.shell || !!state.localFirst,
}));
const refreshNowPages = new Set();
vi.mock('../lib/refreshNow', () => ({
  onRefreshNow: (fn) => { refreshNowPages.add(fn); return () => refreshNowPages.delete(fn); },
  refreshNow: async () => ({ ok: true, error: null }),
}));
vi.mock('../context/OfflineContext', async () => ({
  ...(await vi.importActual('../context/OfflineContext.jsx')),
  useOffline: () => ({ online: true, onSyncNowDone: state.onSyncNowDone }),
}));
vi.mock('../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: 't1', businessProfile: state.profile }) }));
vi.mock('../context/AuthContext', () => ({ useAuth: () => ({ currentUser: { id: 'u1' } }) }));
vi.mock('../hooks/useRefetchOnFocus', () => ({ default: () => {} }));
vi.mock('../hooks/useDashboardKpis', () => ({ useDashboardKpis: () => state.kpis, kpisJustRead: () => false }));
vi.mock('../hooks/useInventory', () => ({ useInventory: () => state.inventory }));
vi.mock('../hooks/useSales', () => ({ useSales: () => state.sales }));
vi.mock('../hooks/usePurchases', () => ({ usePurchases: () => state.purchases }));
vi.mock('../hooks/useFinance', () => ({ useFinance: () => state.finance }));
vi.mock('../hooks/usePeople', () => ({ usePeople: () => state.people }));
vi.mock('../hooks/useStaffDues', () => ({ useStaffDues: () => state.staff }));
vi.mock('../hooks/useOperations', () => ({ useOperations: () => state.ops }));
vi.mock('../hooks/useAccounts', () => ({ useAccounts: () => state.accounts }));
// The web's narrow reads: the period's rows and the two server balances.
vi.mock('../hooks/useDashboardReads', () => ({
  useHoldListReads: () => {}, useReleaseListReads: () => {},
  useListsUpdating: () => !!state.listsUpdating,
  useBusinessToday: () => todayISOInAppTZ(),
  useListAnswer: (table) => state.answers?.[table] || 'answered',
  useSavedFigure: (_u, _t, part, _k, fresh, _at, failed) => (fresh || failed ? null : state.saved?.[part] || null),
  useWindowRows: (tenantId, table) => state.window[table],
  useRecentRows: () => state.recent,
  useDashboardBalances: () => state.balances,
  useAfterFirstFigures: (...args) => { state.waits?.push(args); return true; },
}));
vi.mock('../hooks/useGoneSupplierBills', () => ({ default: (tenantId) => ({ gone: (tenantId && state.gone) || [], refetch: () => {} }) }));
vi.mock('../hooks/useTopSellingItems', () => ({ useTopSellingItems: () => state.top }));
vi.mock('../components/reports/usePLRanged', () => ({ default: (from, to) => (from ? { forKey: `${from}|${to}`, ...state.pl, ...state.plBy?.(from, to) } : { pl: null, loading: true, error: null, refetch: () => {} }) }));
vi.mock('../components/AppLayout', () => ({ DashboardQuickActions: () => null }));
vi.mock('../components/BannerCarousel', () => ({ default: () => null }));
vi.mock('../components/ExpiryAlertCard', () => ({ default: () => null }));
vi.mock('../components/backup/FreshBackupNotice', () => ({ default: () => null }));
vi.mock('../components/DailyRevenueTrendChart', () => ({ default: () => null }));

// The unit-test runner uses the classic JSX transform; the app's build does not
// need React in scope, so some components do not import it.
globalThis.React = React;
const { default: Dashboard } = await import('./Dashboard.jsx');
const { todayISOInAppTZ } = await import('../lib/utils');

const render = () => renderToStaticMarkup(<MemoryRouter><Dashboard /></MemoryRouter>);
const text = (html) => html.replace(/<[^>]+>/g, ' ').replace(/\s+/g, ' ');

const running = () => {
  const today = todayISOInAppTZ();
  Object.assign(state, {
    profile: { currencySymbol: '₹', gst_no: 'X' },
    kpis: { data: { today_sales: 1200, today_expenses: 90, today_purchases: 500, outstanding_collections: 700, total_products: 3, low_stock_items: 0 }, forDate: today, error: null, refetch: () => {} },
    inventory: ok({ products: [{ id: 'p1', name: 'Item A', stock: 5 }], inventoryBalances: [] }),
    sales: ok({ sales: [{ id: 's1', date: today, totalAmount: 1200 }, { id: 's0', date: '2025-01-01', totalAmount: 1000 }] }),
    // Desktop-only hooks: on the web they are handed no tenant and read nothing.
    purchases: ok({ purchases: [], suppliers: [] }),
    finance: ok({ expenses: [], dayBook: [] }),
    window: {
      expenses: ok({ rows: [{ id: 'e1', date: today, amount: 90, category: 'Transport' }] }),
      purchases: ok({ rows: [{ id: 'pu1', date: today, total_amount: 500 }] }),
    },
    recent: ok({ rows: [{ id: 'e1', date: today, amount: 90, category: 'Transport' }] }),
    // get_account_balances / get_supplier_owed, as the server answers them.
    balances: {
      cash: { value: 2500, source: 'accounts' }, cashError: null,
      owed: { total: 500, count: 1, owing: [{ id: 'v1', name: 'Supplier One', owed: 500 }] }, owedError: null,
      settled: true, refetch: () => {},
    },
    people: ok({ clients: [{ id: 'c1', name: 'Client One', outstanding_balance: 700 }], employees: [], users: [{ id: 'u1' }, { id: 'u2' }] }),
    staff: { rows: [], total: 0, ready: true, error: null, refetch: () => {} },
    top: ok({ rows: [{ key: 'p1', name: 'Item A', qty: 2, value: 1200, rank: 1, share: 100 }], itemCount: 1 }),
    pl: { pl: { gross_profit: 300 }, loading: false, error: null, refetch: () => {} },
    desk: false,
    gone: [],
    shell: false,
    localFirst: false,
    onSyncNowDone: () => () => {},
    ops: ok({ routes: [], movementLog: [], movementError: null, movementLoading: false, refetchMovements: () => {} }),
    accounts: ok({ accounts: [], balances: {}, ledgerError: null, ledgerLoading: false }),
  });
};

describe('Dashboard renders', () => {
  beforeEach(running);

  it('a running shop: two rows of four figures, the lists, no setup guide', () => {
    const t = text(render());
    for (const label of ['For the period', 'Right now', 'Sales today', 'Profit today', 'Expenses today', 'Purchases today',
      'Cash balance', 'Owed to you', 'You owe', 'Salary pending', 'Top-selling items', 'You owe most', 'Owed to you most']) {
      expect(t).toContain(label);
    }
    expect(t).toContain('Today, compared with yesterday at this time');
    // get_pl_ranged is whole days: profit's pill waits for the end of the day.
    expect(t).toContain('compares at end of day');
    expect(t).toContain('₹300');          // profit, straight from get_pl_ranged
    expect(t).toContain('to 1 supplier');
    expect(t).toContain('Supplier One');
    expect(t).not.toContain('Set up your shop');
  });

  it('below the fold waits for the first figures, at most 2 seconds on desktop and 8 on the web', () => {
    for (const [desk, limit] of [[true, 2000], [false, 8000]]) {
      Object.assign(state, { desk, waits: [] });
      render();
      expect(state.waits.length).toBeGreaterThan(0);
      for (const [, maxWaitMs] of state.waits) expect(maxWaitMs).toBe(limit);
    }
  });

  it('a new shop shows the setup guide with steps ticked from its data', () => {
    state.sales = ok({ sales: [] });
    state.profile = { currencySymbol: '₹', gst_no: '' };
    state.people = ok({ clients: [], employees: [], users: [{ id: 'u1' }] });
    state.top = ok({ rows: [], itemCount: 0 });
    const t = text(render());
    expect(t).toContain('Set up your shop');
    expect(t).toContain('2 of 5 done');
    expect(t).toContain('nothing to compare yet');
    expect(t).toContain('No items sold yet');
    expect(t).toContain('your first sale shows here');
  });

  it('a failed read says so instead of showing zeros', () => {
    state.balances = { ...state.balances, owed: null, owedError: 'boom' };
    state.pl = { pl: null, loading: false, error: 'boom', refetch: () => {} };
    state.top = ok({ rows: [], itemCount: 0, error: 'boom' });
    const t = text(render());
    expect(t).toContain('Supplier bills could not be loaded');
    expect(t).toContain('Top-selling items could not be loaded');
    expect(t).toContain('Could not load');
  });

  it('Salary pending says it could not load, never ₹0, when the server figure fails', () => {
    state.people = ok({ ...state.people, employees: [{ id: 'e1', name: 'Staff A' }] });
    state.staff = { rows: [], total: null, ready: false, error: new Error('down'), refetch: () => {} };
    const t = text(render());
    const tile = t.slice(t.indexOf('Salary pending'), t.indexOf('Salary pending') + 60);
    expect(tile).toContain('Could not load');
    expect(tile).not.toContain('₹0');
    expect(t).toContain('Salary dues');
  });

  it('Cash balance and You owe are the server\'s figures', () => {
    const t = text(render());
    expect(t).toContain('Cash balance ₹2,500 all cash and bank');
    expect(t).toContain('You owe ₹500 to 1 supplier');
    expect(t).toContain('Supplier One ₹500');
    // Owed to you is get_dashboard_kpis.outstanding_collections.
    expect(t).toContain('Owed to you ₹700');
  });

  it('a failed balance read shows the server\'s reason, never ₹0', () => {
    state.balances = {
      cash: null, cashError: 'permission denied for function get_account_balances',
      owed: null, owedError: 'function get_supplier_owed(uuid) does not exist',
      settled: true, refetch: () => {},
    };
    const t = text(render());
    const cash = t.slice(t.indexOf('Cash balance'), t.indexOf('Owed to you'));
    // Cash balance is a "needs internet" figure (offline-message board D, the
    // small version): online but failed, it says so, offers Try again and
    // keeps the server's own words on the Details line.
    expect(cash).toContain('Did not load');
    expect(cash).toContain('Try again');
    expect(cash).toContain('Details: permission denied for function get_account_balances');
    expect(cash).not.toContain('₹0');
    const owe = t.slice(t.indexOf('You owe'), t.indexOf('Salary pending'));
    expect(owe).toContain('Could not load: function get_supplier_owed(uuid) does not exist');
    expect(owe).not.toContain('₹0');
    expect(t).toContain('Supplier bills could not be loaded function get_supplier_owed(uuid) does not exist');
  });

  it('while the balances and the period rows are read, the tiles show a dash, not a number', () => {
    state.balances = { cash: null, cashError: null, owed: null, owedError: null, settled: false, refetch: () => {} };
    state.kpis = { data: null, error: null, refetch: () => {} };
    state.window = { expenses: { rows: null, loading: true, error: null, refetch: () => {} }, purchases: { rows: null, loading: true, error: null, refetch: () => {} } };
    const t = text(render());
    for (const [from, to] of [['Cash balance', 'Owed to you'], ['Owed to you', 'You owe'], ['You owe', 'Salary pending'],
      ['Expenses today', 'Purchases today'], ['Purchases today', 'Right now']]) {
      const tile = t.slice(t.indexOf(from), t.indexOf(to));
      expect(tile).toContain('—');
      expect(tile).not.toMatch(/₹\d/);
    }
  });

  it('until the server answers, saved figures show as saved, and cash never does', () => {
    state.balances = { cash: null, cashError: null, owed: null, owedError: null, settled: false, refetch: () => {} };
    state.kpis = { data: null, error: null, refetch: () => {} };
    state.pl = { pl: null, loading: true, error: null, refetch: () => {} };
    const at = Date.now();
    state.saved = {
      kpis: { value: { today_sales: 7111, today_expenses: 72, today_purchases: 73 }, at }, collections: { value: { total: 7444 }, at },
      owed: { value: { total: 7555, count: 1, owing: [] }, at: at - 3 * 86400000 }, pl: { value: { gross_profit: 7666 }, at },
    };
    state.listsUpdating = true;
    try {
      const t = text(render());
      for (const [from, to, fig] of [['Sales today', 'Profit today', '₹7,111'], ['Profit today', 'Expenses today', '₹7,666'],
        ['Owed to you', 'You owe', '₹7,444'], ['You owe', 'Salary pending', '₹7,555']]) {
        const tile = t.slice(t.indexOf(from), t.indexOf(to));
        expect(tile).toContain(fig);
        expect(tile).toMatch(/Saved .* · updating/);
      }
      expect(t.slice(t.indexOf('Cash balance'), t.indexOf('Owed to you'))).toContain('—');
    } finally { state.saved = null; state.listsUpdating = false; }
  });

  const tile = (t, from, to) => t.slice(t.indexOf(from), t.indexOf(to));

  it('an empty list says "Loading" until the server has answered, and what it means after', () => {
    state.sales = ok({ sales: [] });
    state.people = ok({ clients: [], employees: [], users: [] });
    state.inventory = ok({ products: [], inventoryBalances: [] });
    state.kpis = { ...state.kpis, data: { ...state.kpis.data, outstanding_collections: 0 } };
    const claims = ['No sales', 'your first sale', 'after your first sale', 'obody owes you', 'no credit sales yet', 'no staff added', 'No staff yet', 'Nothing to reorder', 'All stocked', 'Set up your shop'];
    state.answers = { sales: 'waiting', clients: 'waiting', employees: 'waiting', products: 'waiting', users: 'waiting' };
    try {
      let t = text(render());
      for (const c of claims) expect(t).not.toContain(c);
      expect(t).toContain('Loading');
      state.answers = { sales: 'failed', clients: 'failed', employees: 'failed', products: 'failed', users: 'failed' };
      t = text(render());
      for (const c of claims) expect(t).not.toContain(c);
      expect(t).toContain('Clients could not be updated');
    } finally { state.answers = null; }
    const t = text(render());
    for (const c of ['No sales yet this month', 'Nobody owes you money', 'no staff added', 'Nothing to reorder']) expect(t).toContain(c);
  });

  it("yesterday's figures are not shown as today's", () => {
    state.kpis = { ...state.kpis, forDate: '2020-01-01', data: { ...state.kpis.data, today_sales: 98765 } };
    state.window = { expenses: { rows: null, loading: true }, purchases: { rows: null, loading: true } };
    const t = text(render());
    expect(t).not.toContain('98,765');
    expect(tile(t, 'Sales today', 'Profit today')).toContain('—');
    expect(tile(t, 'Owed to you', 'You owe')).toContain('₹700');   // a balance, not a day's figure
  });

  it("when the server's figures fail, the ones added up here say so", () => {
    state.kpis = { data: null, error: 'boom', refetch: () => {} };
    const t = text(render());
    for (const [from, to, fig] of [['Sales today', 'Profit today', '₹1,200'], ['Expenses today', 'Purchases today', '₹90'], ['Purchases today', 'Right now', '₹500']]) {
      expect(tile(t, from, to)).toContain(fig);
      expect(tile(t, from, to)).toContain('Worked out on this device · could not update');
    }
  });

  it('no profit comparison until this period has its own profit and the previous period its own', async () => {
    const { installMiniDom } = await import('../test/miniDom.js');
    const dom = installMiniDom();
    const { act } = await import('react');
    const { createRoot } = await import('react-dom/client');
    const root = createRoot(dom.container);
    const today = todayISOInAppTZ();
    const show = async (plBy) => {
      state.plBy = plBy;
      await act(async () => { root.render(<MemoryRouter key={Math.random()}><Dashboard /></MemoryRouter>); });
      const all = (n) => [n, ...(n.childNodes || []).flatMap(all)];
      const tab = all(dom.container).find((n) => n.getAttribute?.('role') === 'tab' && n.textContent === 'Last month');
      await act(async () => { tab[Object.keys(tab).find((k) => k.startsWith('__reactProps$'))].onClick(); });
      return tile(dom.container.textContent, 'Profit last month', 'Expenses last month');
    };
    // The month before last ends more than a month ago; last month does not.
    const prior = (to) => (new Date(today) - new Date(to)) > 31 * 86400000 || to.slice(0, 7) < new Date(new Date(`${today.slice(0, 7)}-01`) - 86400000).toISOString().slice(0, 7);
    try {
      let t = await show((_f, to) => (prior(to) ? {} : { pl: null, forKey: null }));
      expect(t).toContain('—');
      expect(t).not.toMatch(/%/);
      t = await show((_f, to) => (prior(to) ? { forKey: 'another|period' } : {}));
      expect(t).toContain('₹300');
      expect(t).not.toMatch(/%/);
      t = await show(() => ({}));
      expect(t).toMatch(/%/);
    } finally {
      state.plBy = null;
      await act(async () => root.unmount());
      dom.cleanup();
    }
  });

  it('an old answer being read again, or whose re-read failed, is marked', () => {
    const fetchedAt = new Date(Date.now() - 5 * 60_000);
    state.kpis = { ...state.kpis, fetchedAt, loading: true };
    expect(tile(text(render()), 'Sales today', 'Profit today')).toMatch(/Saved .* · updating/);
    state.kpis = { ...state.kpis, loading: false, error: 'boom' };
    expect(tile(text(render()), 'Sales today', 'Profit today')).toMatch(/Saved .* · may be out of date/);
    state.kpis = { ...state.kpis, fetchedAt: new Date(), loading: true, error: null };
    expect(tile(text(render()), 'Sales today', 'Profit today')).not.toContain('Saved');
  });

  // Approved offline-message board B: the desktop app with no internet.
  describe('desktop, no internet', () => {
    const today = () => todayISOInAppTZ();
    const deskOffline = async () => {
      const { offlineError } = await import('../lib/needsInternet');
      state.desk = true;
      state.finance = ok({ expenses: [], dayBook: [{ date: today(), closing_balance: 43210 }] });
      state.accounts = ok({ accounts: [{ id: 'C', type: 'CASH', name: 'Cash' }], balances: { C: 999 }, ledgerError: offlineError(), ledgerLoading: false });
      state.ops = ok({ routes: [], movementLog: [], movementError: offlineError(), movementLoading: false, refetchMovements: () => {} });
    };

    it('Cash balance: a grey "Needs internet" chip, no figure, no Day Book fallback, no ₹0', async () => {
      await deskOffline();
      const out = render();
      const t = text(out);
      const cash = t.slice(t.indexOf('Cash balance'), t.indexOf('Owed to you'));
      expect(cash).toContain('Needs internet');
      expect(cash).toContain('Connect to see cash and bank');
      expect(cash).not.toMatch(/₹/);
      expect(t).not.toContain('43,210');   // the Day Book's closing balance
      expect(t).not.toContain('999');      // the opening balance alone
      // The rest of the row is unchanged.
      expect(t).toContain('Owed to you ₹700');
    });

    it('Stock turnover: the chip where the % was, and no meter bar', async () => {
      await deskOffline();
      const out = render();
      const t = text(out);
      const row = t.slice(t.indexOf('Stock turnover'), t.indexOf('Stock turnover') + 80);
      expect(row).toContain('Connect to see how fast stock moves');
      expect(row).toContain('Needs internet');
      expect(row).not.toMatch(/\d%/);
      // No meter bar under it: an empty bar reads as 0%.
      const turnoverHtml = out.slice(out.indexOf('Stock turnover'), out.indexOf('Reorder soon'));
      expect(turnoverHtml).not.toContain('bg-ink-2');
    });

    it('online again: the figures, with the meter back', async () => {
      await deskOffline();
      state.accounts = ok({ accounts: [{ id: 'C', type: 'CASH', name: 'Cash' }], balances: { C: 2500 }, ledgerError: null, ledgerLoading: false });
      state.ops = ok({ routes: [], movementLog: [], movementError: null, movementLoading: false, refetchMovements: () => {} });
      const out = render();
      const t = text(out);
      expect(t).toContain('Cash balance ₹2,500 all cash and bank');
      expect(t).not.toContain('Needs internet');
      expect(out.slice(out.indexOf('Stock turnover'), out.indexOf('Reorder soon'))).toContain('bg-ink-2');
      expect(t).toMatch(/Stock turnover \d+%/);
    });

    it('internet back and reading: "Getting the latest", still no figure', async () => {
      await deskOffline();
      state.accounts = { ...state.accounts, ledgerLoading: true };
      const t = text(render());
      const cash = t.slice(t.indexOf('Cash balance'), t.indexOf('Owed to you'));
      expect(cash).toContain('Getting the latest');
      expect(cash).not.toMatch(/₹/);
    });
  });

  describe('Refresh button and Sync now (approved one-sync board D)', () => {
    const REFRESH = 'aria-label="Refresh all figures"';

    it('the web has no Refresh button any more: Refresh now is in the top bar menu', () => {
      expect(render()).not.toContain(REFRESH);
      expect(render()).not.toContain('Refresh all figures');
    });

    it('the desktop app has none: Sync now in the top bar does that job', () => {
      state.desk = true; state.shell = true;
      expect(render()).not.toContain(REFRESH);
    });

    // Mounted, so the effects run: the desktop Dashboard listens for a
    // finished Sync now and re-reads its figures (what Refresh did).
    const mount = async () => {
      const { installMiniDom } = await import('../test/miniDom.js');
      const dom = installMiniDom();
      const { act } = await import('react');
      const { createRoot } = await import('react-dom/client');
      const root = createRoot(dom.container);
      await act(async () => { root.render(<MemoryRouter><Dashboard /></MemoryRouter>); });
      return { act, done: async () => { await act(async () => root.unmount()); dom.cleanup(); } };
    };
    const listen = () => {
      const listeners = new Set();
      state.onSyncNowDone = vi.fn((fn) => { listeners.add(fn); return () => listeners.delete(fn); });
      return listeners;
    };

    it('desktop: a finished Sync now re-reads the figures, and the listener goes on unmount', async () => {
      state.desk = true; state.shell = true;
      const listeners = listen();
      const refetchInventory = vi.fn(); const refetchSales = vi.fn(); const refetchKpis = vi.fn();
      state.inventory = { ...state.inventory, refetch: refetchInventory };
      state.sales = { ...state.sales, refetch: refetchSales };
      state.kpis = { ...state.kpis, refetch: refetchKpis };
      const m = await mount();
      try {
        expect(listeners.size).toBe(1);
        refetchInventory.mockClear(); refetchSales.mockClear(); refetchKpis.mockClear();
        await m.act(async () => { for (const fn of listeners) fn('2026-12-06T05:00:00Z'); });
        expect(refetchInventory).toHaveBeenCalledTimes(1);
        expect(refetchSales).toHaveBeenCalledTimes(1);
        expect(refetchKpis).toHaveBeenCalledTimes(1);
      } finally {
        await m.done();
      }
      expect(listeners.size).toBe(0);
    });

    it('web: does not listen to Sync now, so no page reads more than before', async () => {
      listen();
      const m = await mount();
      try {
        expect(state.onSyncNowDone).not.toHaveBeenCalled();
      } finally {
        await m.done();
      }
    });

    it('web: no page-wide listener; each read outside the shared store joins Refresh now itself (hooks/usePageRead)', async () => {
      const m = await mount();
      try {
        expect(refreshNowPages.size).toBe(0);
      } finally {
        await m.done();
      }
    });

    it('desktop does not listen to Refresh now (Sync now does that job)', async () => {
      state.desk = true; state.shell = true;
      listen();
      const m = await mount();
      try {
        expect(refreshNowPages.size).toBe(0);
      } finally {
        await m.done();
      }
    });

    it('a local-first web shop listens to Sync now, like the desktop, and not to Refresh now', async () => {
      state.localFirst = true;
      const listeners = listen();
      const m = await mount();
      try {
        expect(listeners.size).toBe(1);
        expect(refreshNowPages.size).toBe(0);
        expect(render()).not.toContain(REFRESH);
      } finally {
        await m.done();
      }
    });
  });
});

describe('unpaid bills of a supplier no longer listed', () => {
  beforeEach(running);
  const said = () => text(render().replace(/<!-- -->/g, ''));
  const NOTE = /2 unpaid bills of Old Name \(₹630\.00\) are from a supplier who is not on the suppliers list/;

  it('web: said on the You owe card', () => {
    state.gone = [{ name: 'Old Name', count: 2, unpaid: 630 }];
    expect(said()).toMatch(NOTE);
  });

  it('desktop: worked out from the lists it has, not while they load', () => {
    state.desk = true;
    const purchases = [{ id: 'g1', supplier_id: 'gone', supplier_name: 'Old Name', total_amount: 600, paid_amount: 0, date: '2026-11-03' },
      { id: 'g2', supplier_id: 'gone', supplier_name: 'Old Name', total_amount: 30, paid_amount: 0, date: '2026-11-04' }];
    state.purchases = ok({ purchases, suppliers: [{ id: 'v1', name: 'Supplier One' }] });
    expect(said()).toMatch(NOTE);
    state.purchases = ok({ purchases, suppliers: [], loading: true });
    expect(said()).not.toContain('not on the suppliers list');
    // Nor before the supplier list is answered, though nothing says "loading".
    state.purchases = ok({ purchases, suppliers: [] });
    state.answers = { suppliers: 'waiting' };
    expect(said()).not.toContain('not on the suppliers list');
  });

  it('nothing to say when there are none', () => {
    expect(said()).not.toContain('not on the suppliers list');
  });
});
