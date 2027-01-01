import React, { act } from 'react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { installMiniDom } from '../../test/miniDom';
import { pinClock } from '../../test/pinClock.js';

// In January "This Month" and "This Year" are the same days: choosing one reads
// nothing again. The day here is in December.
pinClock();

/**
 * After "Sync now" an open report changes all its figures in one swap: a slow read
 * never leaves new rows beside old ones, and a failed one takes nothing away.
 */
const sync = vi.hoisted(() => ({ listeners: new Set() }));
const server = vi.hoisted(() => ({ client: null }));
vi.mock('../../context/OfflineContext', () => {
  const v = { onSyncNowDone: (fn) => { sync.listeners.add(fn); return () => sync.listeners.delete(fn); } };
  return { useOffline: () => v };
});
vi.mock('../../lib/supabase', () => ({ supabase: { from: (...a) => server.client.from(...a), rpc: (...a) => server.client.rpc(...a) } }));
vi.mock('../../lib/realtime', () => ({ realtimeEnabled: () => false }));
vi.mock('../../context/TenantContext', () => {
  const v = { currentTenantId: 't1', businessProfile: {}, currentTenant: { name: 'Shop' }, hasPermission: () => true };
  return { useTenant: () => v };
});
vi.mock('../../context/AuthContext', () => ({ useAuth: () => ({ hasPermission: () => true }) }));
vi.mock('../../context/NotificationContext', () => ({ useNotifications: () => ({ addNotification() {} }) }));

const { createClient } = await import('@supabase/supabase-js');
const { createRoot } = await import('react-dom/client');
const { MemoryRouter } = await import('react-router-dom');
const { default: RefreshTogether } = await import('./RefreshTogether');
const { default: CompleteReads } = await import('./CompleteReads');

const day = new Date().toLocaleDateString('en-CA', { timeZone: 'Asia/Kolkata' });
const bill = (id, amount) => ({
  id, tenant_id: 't1', date: day, created_at: `${day}T06:00:00Z`, totalAmount: amount, paidAmount: 0, totalCogs: 0, paymentStatus: 'UNPAID',
  status: 'COMPLETED', paymentMethod: 'CREDIT', deleted_at: null, voided_at: null, shopId: 'c1',
  items: [{ id: 'p1', productId: 'p1', name: 'Rice', quantity: 1, price: amount, rate: amount }],
  sale_items: [{ product_id: 'p1', quantity: 1, unit_price: amount, line_total: amount, deleted_at: null }],
});
const pl = (revenue) => [{ revenue_net: revenue, output_gst: 0, cogs: 0, returns_total: 0, expenses: 0, gross_profit: revenue, net_profit: revenue }];
const books = (amount) => [
  { code: '1100', name: 'Receivables', type: 'ASSET', normal_balance: 'DEBIT', balance: amount },
  { code: '4000', name: 'Sales', type: 'REVENUE', normal_balance: 'CREDIT', balance: amount },
];
const zero = { taxable: 0, cgst: 0, sgst: 0, igst: 0, cess: 0 };

// What the server holds: `answers[name]`; `slow` waits for `release`, `down` fails.
let srv; let dom; let root;
beforeEach(() => {
  vi.spyOn(console, 'error').mockImplementation(() => {});
  dom = installMiniDom(); globalThis.IS_REACT_ACT_ENVIRONMENT = true;
  srv = { asked: [], slow: null, down: null, release: () => {}, answers: {
    sales: [bill('s1', 1940)], clients: [{ id: 'c1', tenant_id: 't1', name: 'Asha', outstanding_balance: 1940 }],
    products: [{ id: 'p1', tenant_id: 't1', name: 'Rice', category: 'Grain', costPrice: 0, sellingPrice: 100, stock: 1 }],
    get_pl_ranged: pl(1940), get_gl_balances: books(1940), get_unpaid_sales: [],
    get_gstr1_outward: { bills: [], totals: zero }, get_gstr3b_outward: { section3_1: {} }, get_gstr3b_inward: { itc: {} },
    get_gstr3b_setoff: { cash: {}, liability: {}, cash_total: 0 },
  } };
  server.client = createClient('https://fake.supabase.co', 'anon', { global: { fetch: async (url, init = {}) => {
    const name = new URL(url).pathname.replace(/^\/rest\/v1\/(rpc\/)?/, '');
    srv.asked.push(`${name} ${new URL(url).search} ${init.body || ''}`);
    const answer = srv.answers[name] || [];
    if (srv.slow === name) await new Promise((r) => { srv.release = r; });
    if (srv.down === name) return new Response('{"message":"no answer"}', { status: 400, headers: { 'content-type': 'application/json' } });
    return new Response(JSON.stringify(answer), { status: 200, headers: { 'content-type': 'application/json' } });
  } } });
});
afterEach(async () => { await act(async () => root?.unmount()); root = null; dom.cleanup(); vi.restoreAllMocks(); });

const settle = async () => { for (let i = 0; i < 12; i += 1) await act(async () => { await new Promise((r) => setTimeout(r, 3)); }); };
const all = (n, out = []) => { for (const c of n.childNodes || []) { if (c.nodeType === 1) { out.push(c); all(c, out); } } return out; };
const buttons = () => all(dom.container).filter((n) => n.nodeName === 'BUTTON');
const click = async (words) => {
  const b = buttons().find((n) => n.textContent.includes(words));
  await act(async () => { b[Object.keys(b).find((k) => k.startsWith('__reactProps$'))].onClick({ stopPropagation() {}, preventDefault() {} }); });
  await settle();
};
const text = () => dom.container.textContent;
const hidden = () => all(dom.container).some((n) => n.hasAttribute('hidden'));
const open = async (name) => {
  const { default: Report } = await import(`./${name}.jsx`);
  root = createRoot(dom.container);
  await act(async () => root.render(<MemoryRouter><RefreshTogether><CompleteReads><Report /></CompleteReads></RefreshTogether></MemoryRouter>));
  await settle();
};
const syncNow = async () => { await act(async () => { sync.listeners.forEach((fn) => fn('now')); }); await settle(); };

const { readFileSync } = await import('node:fs');
const page = readFileSync(new URL('../../pages/Reports.jsx', import.meta.url), 'utf8');
const NOT_REPORTS = ['CompleteReads', 'RefreshTogether'];
const reports = [...page.matchAll(/from '\.\.\/components\/reports\/(\w+)'/g)].map((m) => m[1]).filter((n) => !NOT_REPORTS.includes(n));

it('the reports page wraps every report', () => {
  expect(page).toContain('<RefreshTogether><CompleteReads><Page /></CompleteReads></RefreshTogether>');
  expect(reports.length).toBeGreaterThan(25);
});

describe('everything a report reads is read again, once', () => {
  it.each(reports)('%s', async (name) => {
    await open(name);
    const first = [...srv.asked].sort();
    expect(first.length).toBeGreaterThan(0);
    srv.asked = [];
    await syncNow();
    expect([...srv.asked].sort()).toEqual(first);
    expect(text()).not.toContain('Refreshing');
    expect(text()).not.toContain('The refresh failed');
  });
});

describe('the client statement', () => {
  const invoice = { id: 's1', tenant_id: 't1' };
  beforeEach(async () => {
    srv.answers.client_payments = [];
    await open('ClientStatementReport');
    await click('Asha');
    expect(text()).toContain('₹1,940.00 Dr');
    // Elsewhere: another bill and a payment.
    srv.answers.sales = [bill(invoice.id, 1940), bill('s2', 300)];
    srv.answers.client_payments = [{ id: 'y1', tenant_id: 't1', client_id: 'c1', amount: 800, date: day, payment_method: 'CASH', created_at: `${day}T07:00:00Z`, allocated_to: [] }];
  });
  const closing = () => /Closing Balance(.*?)(Dr|Cr)/.exec(text())?.[1];

  it.each(['client_payments', 'account_transactions', 'clients'])('with %s held back the old statement stays whole, then all of it changes', async (slow) => {
    srv.slow = slow;
    await syncNow();
    expect(closing()).toBe('₹1,940.00 ');
    expect(text()).toContain('Refreshing… the figures below are from before.');
    expect(hidden()).toBe(false);
    srv.slow = null;
    await act(async () => srv.release()); await settle();
    expect(closing()).toBe('₹1,440.00 ');
    expect(text()).not.toContain('Refreshing');
  });

  it.each(['client_payments', 'account_transactions'])('with %s failing the old statement stays, says so, and Retry reads it', async (down) => {
    srv.down = down;
    await syncNow();
    expect(closing()).toBe('₹1,940.00 ');
    expect(text()).toContain('The refresh failed: no answer');
    expect(text()).toContain('The figures below are from before it.');
    expect(text()).not.toContain('could not load');
    srv.down = null;
    await click('Retry');
    expect(closing()).toBe('₹1,440.00 ');
    expect(text()).not.toContain('The refresh failed');
  });

  it('pressed twice: the first round, slower, never lands', async () => {
    srv.slow = 'client_payments';
    await syncNow();
    const first = srv.release;
    srv.slow = null;
    srv.answers.sales = [bill('s1', 1940)];
    await syncNow();
    expect(closing()).toBe('₹1,140.00 ');
    await act(async () => first()); await settle();
    expect(closing()).toBe('₹1,140.00 ');
  });
});

describe('Bill Profit and the P&L it is compared with', () => {
  beforeEach(async () => {
    await open('BillWiseProfitReport');
    expect(text()).toContain('Ties to P&L');
    srv.answers.sales = [bill('s1', 1940), bill('s2', 300)];
    srv.answers.get_pl_ranged = pl(2240);
  });

  it('change together', async () => {
    srv.slow = 'get_pl_ranged';
    await syncNow();
    expect(text()).toContain('Ties to P&L');
    expect(text()).not.toContain('2,240');
    srv.slow = null;
    await act(async () => srv.release()); await settle();
    expect(text()).toContain('2,240');
    expect(text()).toContain('Ties to P&L');
  });

  it('another period chosen after a failed refresh: nothing is shown until everything has been read', async () => {
    srv.down = 'products';
    await syncNow();
    expect(text()).toContain('The figures below are from before it.');
    await click('This Year');
    expect(hidden()).toBe(true);
    expect(text()).toContain('Nothing is shown, because some of the figures would be older than others.');
    srv.down = null;
    await click('Retry');
    expect(hidden()).toBe(false);
    expect(text()).toContain('2,240');
    expect(text()).toContain('Ties to P&L');
  });
});

describe('the reports with reads of their own keep their figures when the refresh fails', () => {
  it.each([['FinancialReport', 'get_pl_ranged', '1,940'], ['TrialBalanceReport', 'get_gl_balances', '1,940'], ['BalanceSheetReport', 'get_gl_balances', '1,940']])('%s', async (name, down, figure) => {
    await open(name);
    expect(text()).toContain(figure);
    srv.answers.get_pl_ranged = pl(2240); srv.answers.get_gl_balances = books(2240);
    srv.down = down;
    await syncNow();
    expect(text()).toContain(figure);
    expect(text()).toContain('The refresh failed: no answer');
    srv.down = null;
    await click('Retry');
    expect(text()).toContain('2,240');
    expect(text()).not.toContain('The refresh failed');
  });

  it('a report that never loaded keeps its own words', async () => {
    srv.down = 'get_gl_balances';
    await open('BalanceSheetReport');
    await syncNow();
    expect(text()).not.toContain('The refresh failed');
    expect(text()).toContain('no answer');
  });
});
