/**
 * Screens whose reads hold more rows than one answer: the server gives 1,000 a
 * request, and each screen must have all of them.
 */
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import React, { act } from 'react';
import { installMiniDom } from './test/miniDom';
import { fakePostgrest } from './lib/fakePostgrest.testutil.js';

const server = vi.hoisted(() => ({ client: null }));
const seen = vi.hoisted(() => ({ statement: null, sales: [] }));
vi.mock('./lib/supabase', () => ({ supabase: { from: (...a) => server.client.from(...a), rpc: (...a) => server.client.rpc(...a) }, restRpc: async () => ({ data: null, error: null }), restInsert: async () => ({}), restUpdate: async () => ({}) }));
vi.mock('./lib/offline/hookAdapter', () => ({
  isElectron: () => false,
  fetchWithCache: async (_t, run) => { const r = await run(); return { data: r.data, error: r.error || null }; },
  readCacheThenRevalidate: async (_t, run, onRefresh) => { const r = await run(); onRefresh(r.data); return r.data; },
}));
vi.mock('./lib/realtime', () => ({ realtimeEnabled: () => false }));
vi.mock('./hooks/useRefetchOnFocus', () => ({ default: () => {} }));
vi.mock('./hooks/usePageRead', () => ({ usePageRead: () => {} }));
vi.mock('./hooks/useFreshness', () => ({ useFreshness: () => ({}), useReadOwner: () => null, focusRefresh: () => {} }));
vi.mock('./hooks/useSales', () => ({ useSales: () => ({ sales: seen.sales, invoices: [], loading: false, refetch() {} }) }));
vi.mock('./hooks/usePeople', () => ({ usePeople: () => ({ clients: [{ id: 'c1', name: 'Asha', outstanding_balance: 500 }], loading: false, refetch() {} }) }));
vi.mock('./lib/rustcore/statementShadow', () => ({ shadowCustomerStatement: (_t, input) => { seen.statement = input; } }));
vi.mock('./context/TenantContext', () => ({
  useTenant: () => ({ currentTenantId: 't1', businessProfile: { currencySymbol: '₹' }, currentTenant: { name: 'Shop' }, hasPermission: () => true }),
}));
vi.mock('./context/AuthContext', () => ({ useAuth: () => ({ currentUser: { id: 'u1' }, hasPermission: () => true }) }));
vi.mock('./context/NotificationContext', () => ({ useNotifications: () => ({ addNotification: () => {} }) }));

const { createClient } = await import('@supabase/supabase-js');
const { createRoot } = await import('react-dom/client');
const { MemoryRouter, Routes, Route } = await import('react-router-dom');

const MANY = 1100;
const day = new Date().toLocaleDateString('en-CA', { timeZone: 'Asia/Kolkata' });
const rows = (extra, n = MANY) => Array.from({ length: n }, (_, i) => ({
  id: `r${String(i).padStart(4, '0')}`, tenant_id: 't1', date: day, created_at: `${day}T06:00:00Z`, deleted_at: null, ...extra,
}));

let dom; let root; let pg;
const serve = (tables, opts) => {
  pg = fakePostgrest(tables, opts);
  Object.assign(pg.opts, { maxRows: 1000 }, opts);
  server.client = createClient('https://fake.supabase.co', 'anon', { global: { fetch: pg.fetch } });
};
beforeEach(() => { dom = installMiniDom(); seen.statement = null; seen.sales = []; });
afterEach(async () => {
  if (root) await act(async () => { root.unmount(); });
  root = null; dom.cleanup(); vi.restoreAllMocks();
});
const settle = async () => { for (let i = 0; i < 30; i += 1) await act(async () => { await new Promise((r) => setTimeout(r, 10)); }); };
const show = async (el) => { root = createRoot(dom.container); await act(async () => { root.render(el); }); await settle(); };
const hook = async (use) => {
  const out = {};
  const Probe = () => { out.value = use(); return null; };
  await show(<Probe />);
  return out;
};
const text = () => dom.container.textContent;

describe('every row, past one answer', () => {
  it('Day Book: the day\'s bills and money rows', async () => {
    serve({ sales: rows({ totalAmount: 100 }), expenses: rows({ amount: 1 }) });
    const { useDayBookData } = await import('./hooks/useDayBookData');
    const out = await hook(() => useDayBookData('t1', day));
    expect(out.value.sales).toHaveLength(MANY);
    expect(out.value.expenses).toHaveLength(MANY);
  });

  it('Clients: collected this month counts every receipt', async () => {
    serve({ client_payments: rows({ amount: 100, client_id: 'c1' }) });
    const { default: Clients } = await import('./pages/Clients.jsx');
    await show(<MemoryRouter><Clients /></MemoryRouter>);
    expect(text()).toContain('₹1,10,000');
  });

  it('Item history: sales by client', async () => {
    serve({ sales: rows({ totalAmount: 100, shopId: 'c1', items: [{ id: 'p1', quantity: 1, rate: 100 }] }), clients: [{ id: 'c1', tenant_id: 't1', name: 'Asha', deleted_at: null }] });
    const { default: ItemDetailView } = await import('./pages/inventory/components/ItemDetailView.jsx');
    await show(<MemoryRouter><ItemDetailView product={{ id: 'p1', name: 'Rice' }} tenantId="t1" items={[]} /></MemoryRouter>);
    // The panel is drawn on the page body.
    const page = () => globalThis.document.body.textContent;
    const tab = (n) => (n.nodeName === 'BUTTON' && n.textContent === 'Clients' ? n : [...(n.childNodes || [])].map(tab).find(Boolean));
    const button = tab(globalThis.document.body);
    await act(async () => { button[Object.keys(button).find((k) => k.startsWith('__reactProps$'))].onClick({}); });
    await settle();
    expect(page()).toContain('1100');
    expect(page()).toContain('1,10,000');
  });

  const openByClient = async () => {
    const { default: ItemDetailView } = await import('./pages/inventory/components/ItemDetailView.jsx');
    await show(<MemoryRouter><ItemDetailView product={{ id: 'p1', name: 'Rice' }} tenantId="t1" items={[]} /></MemoryRouter>);
    const tab = (n) => (n.nodeName === 'BUTTON' && n.textContent === 'Clients' ? n : [...(n.childNodes || [])].map(tab).find(Boolean));
    const button = tab(globalThis.document.body);
    await act(async () => { button[Object.keys(button).find((k) => k.startsWith('__reactProps$'))].onClick({}); });
    await settle();
    return globalThis.document.body.textContent;
  };
  const clientRows = (extra) => Array.from({ length: MANY }, (_, i) => ({ id: `c${i}`, tenant_id: 't1', name: `Name ${String(i).padStart(4, '0')}`, deleted_at: null, ...extra }));
  const billOf = (shopId) => rows({ totalAmount: 100, shopId, items: [{ id: 'p1', quantity: 1, rate: 100 }] }, 1);

  it('Item history: a client past the first 1,000 keeps their name', async () => {
    serve({ sales: billOf('c1099'), clients: clientRows() });
    expect(await openByClient()).toContain('Name 1099');
  });

  it('Item history: no by-client table when the names cannot be read', async () => {
    serve({ sales: billOf('c1'), clients: clientRows() }, { failRead: (req) => req.table === 'clients' });
    expect(await openByClient()).toContain('could not read all bills and client names');
  });

  it('Clients: no figure, not zero, when the receipts cannot be read', async () => {
    vi.spyOn(console, 'error').mockImplementation(() => {});
    serve({ client_payments: rows({ amount: 100, client_id: 'c1' }, 3) }, { failRead: (req) => req.table === 'client_payments' });
    const { default: Clients } = await import('./pages/Clients.jsx');
    await show(<MemoryRouter><Clients /></MemoryRouter>);
    expect(text()).toContain('Collected this month—payments not loaded');
    expect(text()).not.toContain('0 receipts');
  });

  it('Profit and loss: the expense breakdown', async () => {
    serve({ expenses: rows({ amount: 100, category: 'Rent' }) }, { rpc: { get_pl_ranged: () => [{}] } });
    const { default: FinancialReport } = await import('./components/reports/FinancialReport.jsx');
    await show(<MemoryRouter><FinancialReport /></MemoryRouter>);
    expect(text()).toContain('1,10,000');
  });

  it.each(['usePurchases', 'useFinance'])('%s: supplier payments', async (name) => {
    serve({ supplier_payments: rows({ amount: 100, supplier_id: 'v1' }), purchase_returns: rows({ total_amount: 1, supplier_id: 'v1' }) });
    const mod = await import(`./hooks/${name}.js`);
    const out = await hook(() => mod[name]('t1'));
    expect(out.value.supplierPayments).toHaveLength(MANY);
    if (name === 'usePurchases') expect(out.value.purchaseReturns).toHaveLength(MANY);
  });

  it('Client account: the receipts of all their bills', async () => {
    // Ids as long as a real one.
    seen.sales = rows({ shopId: 'c1', totalAmount: 100, paidAmount: 100, paymentMethod: 'CREDIT', paymentStatus: 'PAID' })
      .map((r, i) => ({ ...r, id: `SAL-00000000-0000-0000-0000-${String(i).padStart(8, '0')}` }));
    serve({ account_transactions: rows({ ref_type: 'SALE', amount: 100 }).map((r, i) => ({ ...r, ref_id: seen.sales[i].id })) });
    const { default: ClientSettlement } = await import('./pages/ClientSettlement.jsx');
    await show(<MemoryRouter initialEntries={['/c/c1']}><Routes><Route path="/c/:id" element={<ClientSettlement />} /></Routes></MemoryRouter>);
    expect(seen.statement.saleReceipts).toHaveLength(MANY);
    // Ids go in groups, so the request address stays short, and a big client
    // still costs a handful of requests.
    expect(Math.max(...pg.requests.map((r) => r.url.length))).toBeLessThan(6000);
    expect(pg.requests.filter((r) => r.table === 'account_transactions').length).toBeLessThanOrEqual(8);
  });

  it('pending delivery invoices', async () => {
    serve({ invoices: rows({ delivery_required: true, delivery_status: 'PENDING' }) });
    const { useOperations } = await import('./hooks/useOperations');
    const out = await hook(() => useOperations('t1'));
    expect(out.value.deliveryInvoices).toHaveLength(MANY);
  });

  it('a cancelled invoice is not a delivery', async () => {
    const [a, b, c] = rows({ delivery_required: true, delivery_status: 'PENDING', status: 'ISSUED' });
    serve({ invoices: [a, { ...b, status: 'CANCELLED' }, { ...c, status: 'CANCELLED', delivery_status: 'IN_TRANSIT' }] });
    const { useOperations } = await import('./hooks/useOperations');
    const out = await hook(() => useOperations('t1'));
    expect(out.value.deliveryInvoices.map((i) => i.id)).toEqual([a.id]);
    expect(pg.requests.find((q) => q.table === 'invoices').url).toMatch(/payment_status(,|%2C)status(,|%2C)/);
  });
});
