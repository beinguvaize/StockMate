/** 2,300 bills behind a server that answers 1,000 rows a request: a report totals all of them, or none. */
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import React, { act } from 'react';
import { installMiniDom } from '../../test/miniDom';
import { fakePostgrest } from '../../lib/fakePostgrest.testutil.js';

const server = vi.hoisted(() => ({ client: null }));
vi.mock('../../lib/supabase', () => ({ supabase: { from: (...a) => server.client.from(...a), rpc: (...a) => server.client.rpc(...a) } }));
vi.mock('../../lib/realtime', () => ({ realtimeEnabled: () => false }));
vi.mock('../../context/TenantContext', () => ({
  useTenant: () => ({ currentTenantId: 't1', businessProfile: {}, currentTenant: { name: 'Shop' }, hasPermission: () => true }),
}));

vi.mock('../../context/AuthContext', () => ({ useAuth: () => ({ hasPermission: () => true }) }));

const { createClient } = await import('@supabase/supabase-js');
const { createRoot } = await import('react-dom/client');
const { default: CompleteReads } = await import('./CompleteReads');
const { default: useReportData } = await import('./useReportData');

const { MemoryRouter } = await import('react-router-dom');
const day = new Date().toLocaleDateString('en-CA', { timeZone: 'Asia/Kolkata' });
const bills = Array.from({ length: 2300 }, (_, i) => ({
  id: `s${String(i).padStart(4, '0')}`, tenant_id: 't1', date: day, created_at: `${day}T06:00:00Z`, totalAmount: 100, paidAmount: 100,
  paymentStatus: 'PAID', status: 'COMPLETED', paymentMethod: 'CASH', deleted_at: null, shopId: 'c1',
  items: [{ id: 'p1', productId: 'p1', name: 'Rice', quantity: 1, price: 100, rate: 100 }],
  sale_items: [{ product_id: 'p1', quantity: 1, unit_price: 100, line_total: 100, deleted_at: null }],
}));

let pg; let dom; let root;
beforeEach(() => {
  dom = installMiniDom();
  pg = fakePostgrest({ sales: bills, clients: [{ id: 'c1', tenant_id: 't1', name: 'Asha', deleted_at: null }],
    products: [{ id: 'p1', tenant_id: 't1', name: 'Rice', category: 'Grain', costPrice: 0, sellingPrice: 100, stock: 1, deleted_at: null }] });
  pg.opts.maxRows = 1000;
  server.client = createClient('https://fake.supabase.co', 'anon', { global: { fetch: pg.fetch } });
});
afterEach(async () => {
  if (root) await act(async () => { root.unmount(); });
  root = null; vi.restoreAllMocks();
});

const text = () => dom.container.textContent;
const settle = async () => { for (let i = 0; i < 40; i += 1) await act(async () => { await new Promise((r) => setTimeout(r, 5)); }); };
const show = async (el) => { root = createRoot(dom.container); await act(async () => { root.render(<MemoryRouter>{el}</MemoryRouter>); }); await settle(); };

function Total() {
  const { data } = useReportData({ table: 'sales' });
  return <p>Total {data.reduce((t, s) => t + s.totalAmount, 0)} of {data.length}</p>;
}
const thirdPageFails = (req) => req.table === 'sales' && req.params.offset === '2000';

describe('a report read with more rows than one answer holds', () => {
  it('totals all 2,300', async () => {
    await show(<CompleteReads><Total /></CompleteReads>);
    expect(text()).toContain('Total 230000 of 2300');
    expect(text()).not.toContain('could not read');
  });

  it('a failed third page shows the notice and no total; Try again reads it', async () => {
    vi.spyOn(console, 'error').mockImplementation(() => {});
    pg.opts.failRead = thirdPageFails;
    await show(<CompleteReads><Total /></CompleteReads>);
    expect(text()).toContain('This report could not read all bills: 2000 of at least 2300 read.');
    expect(text()).toContain('Total 0 of 0');
    const hidden = [...dom.container.childNodes].find((n) => n.textContent.startsWith('Total'));
    expect(hidden.hasAttribute('hidden')).toBe(true);
    pg.opts.failRead = null;
    const find = (n) => (n.nodeName === 'BUTTON' ? n : [...(n.childNodes || [])].map(find).find(Boolean));
    const button = find(dom.container);
    await act(async () => { button[Object.keys(button).find((k) => k.startsWith('__reactProps$'))].onClick(); });
    await settle();
    expect(text()).toContain('Total 230000 of 2300');
    expect(text()).not.toContain('could not read');
  });
});

describe('the reports that add up sales', () => {
  it.each(['SalePurchaseByPartyReport', 'DailySalesReport', 'AllTransactionsReport', 'PartyProfitReport', 'CategoryProfitReport', 'BillWiseProfitReport', 'BusinessReport'])('%s', async (name) => {
    const { default: Report } = await import(`./${name}.jsx`);
    await show(<CompleteReads><Report /></CompleteReads>);
    expect(text()).toContain('2,30,000');
    expect(text()).not.toContain('could not read');
    expect(pg.requests.some((r) => r.table === 'sales' && r.params.offset === '2000')).toBe(true);
  });
});

describe('AR ageing, whose bills come from a server function', () => {
  const unpaid = bills.map((b) => ({ sale_id: b.id, client_id: 'c1', client_name: 'Asha', sale_date: day, total: 100, paid: 0, unpaid: 100, invoice_id: null }));
  const fn = (failFrom) => () => {
    const q = {
      order: () => q,
      range: async (a, z) => (a >= failFrom ? { data: null, error: { message: 'down' } } : { data: unpaid.slice(a, Math.min(z + 1, a + 1000)), error: null }),
      then: (ok, no) => Promise.resolve({ count: unpaid.length, error: null }).then(ok, no),
    };
    return q;
  };
  const open = async (failFrom) => {
    vi.spyOn(console, 'error').mockImplementation(() => {});
    server.client = { from: server.client.from.bind(server.client), rpc: fn(failFrom) };
    const { default: Report } = await import('./ARAgingReport.jsx');
    await show(<CompleteReads><Report /></CompleteReads>);
  };

  it('adds up all 2,300', async () => {
    await open(Infinity);
    expect(text()).toContain('2,30,000');
    expect(text()).not.toContain('could not read');
  });

  it('a failed third page shows the notice and no total', async () => {
    await open(2000);
    expect(text()).toContain('This report could not read all bills: 2000 of at least 2300 read.');
    expect(text()).not.toContain('2,00,000');
  });
});

it('the reports page wraps every report', async () => {
  const { readFileSync } = await import('node:fs');
  expect(readFileSync(new URL('../../pages/Reports.jsx', import.meta.url), 'utf8')).toContain('<CompleteReads><Page /></CompleteReads>');
});
