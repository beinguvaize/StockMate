import { describe, it, expect, vi, afterEach } from 'vitest';
import { installMiniDom } from '../../test/miniDom';
import React, { act } from 'react';
import accounts from './__fixtures__/customerAccounts.json';

/** The report follows the customer's account: every balance is the one the server keeps. */
const asked = vi.hoisted(() => ({ reads: [], receipts: [], shadow: [], range: null, fail: null, slow: null, of: null, csv: null, again: [] }));
const rowsOf = vi.hoisted(() => new Map());
vi.mock('./useReportData', () => ({ default: ({ table, filters = {}, nullFilters = {} }) => {
  asked.reads.push([table, filters, nullFilters]);
  const key = table + JSON.stringify(filters);
  if (!rowsOf.has(key)) {
    const all = table === 'clients' ? accounts.customers.map((c) => ({ id: c.id, name: `Customer ${c.id}` })) : accounts[table];
    rowsOf.set(key, all.filter((r) => Object.entries(filters).every(([k, v]) => r[k] === v)));
  }
  return { data: asked.of?.[table] || rowsOf.get(key), loading: asked.slow === table, error: asked.fail === table ? 'no answer' : null, refetch: () => { asked.again.push(table); rowsOf.set(key, [...rowsOf.get(key)]); } };
} }));
vi.mock('./reportUtils', async (real) => ({ ...(await real()), presetRange: () => asked.range }));
vi.mock('../../lib/supabase', () => ({ supabase: {} }));
vi.mock('../../lib/saleReceipts', () => ({ readSaleReceipts: async (_c, _t, ids) => {
  asked.receipts.push(ids);
  if (asked.slow === 'cash book') await new Promise(() => {});
  if (asked.fail === 'cash book') throw new Error('no answer');
  return (asked.of?.account_transactions || accounts.account_transactions).filter((a) => ids.includes(a.ref_id));
} }));
vi.mock('../../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: 'T1' }) }));
vi.mock('../../lib/rustcore/statementShadow', () => ({ shadowCustomerStatement: (...a) => { asked.shadow.push(a); } }));

const NOV = { start: '2026-11-01', end: '2026-11-30' };
const DEC = { start: '2026-12-01', end: '2026-12-31' };
const ALL = { start: '2026-01-01', end: '2026-12-31' };

const cls = (n) => String(n.getAttribute?.('class') || n.className || '');
const all = (n, out = []) => { for (const c of n.childNodes || []) { if (c.nodeType === 1) { out.push(c); all(c, out); } } return out; };
const props = (n) => n[Object.keys(n).find((k) => k.startsWith('__reactProps'))];

let done;
afterEach(async () => { await done?.(); done = null; vi.unstubAllGlobals(); });
/** Opens the report for one customer and reads it off the screen. */
async function open(id, range) {
  Object.assign(asked, { reads: [], receipts: [], shadow: [], range, csv: null });
  const { container, cleanup } = installMiniDom();
  globalThis.IS_REACT_ACT_ENVIRONMENT = true;
  const { createRoot } = await import('react-dom/client');
  const { default: Report } = await import('./ClientStatementReport');
  const root = createRoot(container);
  await act(async () => root.render(<Report />));
  const click = (words) => act(async () => props(all(container).find((n) => n.nodeName.toLowerCase() === 'button' && n.textContent.includes(words))).onClick());
  await click(`Customer ${id}`);
  done = async () => { await act(async () => root.unmount()); cleanup(); };
  const rows = all(container).filter((n) => cls(n).includes('print:grid-cols-[')).slice(1).map((n) => n.childNodes.map((c) => c.textContent));
  const text = container.textContent;
  return { rows, text, click, now: () => container.textContent, closing: /Closing Balance(.*?)$/.exec(text)?.[1] ?? null };
}
const written = (b) => `₹${Math.abs(b).toLocaleString('en-IN', { minimumFractionDigits: 2, maximumFractionDigits: 2 })}${b > 0 ? ' Dr' : b < 0 ? ' Cr' : ''}`;

describe("the closing balance is the server's", () => {
  it.each(accounts.customers.map((c) => [c.what, c]))('%s', async (_what, c) => {
    const whole = await open(c.id, ALL);
    if (!whole.rows.length) { // a voided bill leaves nothing on the account
      expect([c.balance, whole.text.includes('No data for selected period')]).toEqual([0, true]);
      return;
    }
    expect(whole.closing).toBe(written(c.balance));
    await done();
    // December alone closes the same: what came before is the opening balance.
    expect((await open(c.id, DEC)).closing).toBe(written(c.balance));
  });
});

describe('a period', () => {
  it('opens with what was owed before it', async () => {
    const { rows } = await open('C12', DEC);
    expect(rows).toEqual([
      ['2026-12-01', 'Opening', 'Opening balance', '—', '—', '₹800.00 Dr'],
      ['2026-12-03', 'Invoice', 'Invoice #INV-0015', '₹300.00', '—', '₹1,100.00 Dr'],
    ]);
  });

  it('a payment is on the day it came in, so a period that ends before it closes unpaid', async () => {
    const nov = await open('C13', NOV);
    expect(nov.closing).toBe('₹800.00 Dr');
    expect(nov.rows.map((r) => r[1])).toEqual(['Invoice']);
    await done();
    const dec = await open('C13', DEC);
    expect(dec.rows.map((r) => [r[0], r[1], r[5]])).toEqual([
      ['2026-12-01', 'Opening', '₹800.00 Dr'], ['2026-12-03', 'Invoice', '₹1,100.00 Dr'], ['2026-12-10', 'Payment', '₹300.00 Dr'],
    ]);
  });

  it('with nothing in it still says what is owed; with no account yet, says so', async () => {
    const quiet = await open('C12', { start: '2026-12-20', end: '2026-12-21' });
    expect(quiet.rows).toEqual([['2026-12-20', 'Opening', 'Opening balance', '—', '—', '₹1,100.00 Dr']]);
    await done();
    expect((await open('C12', { start: '2026-09-01', end: '2026-09-30' })).text).toContain('No data for selected period');
  });
});

describe('returns and money paid back', () => {
  it('are rows of their own, on the screen and in the CSV', async () => {
    const shown = await open('C06', DEC);
    expect(shown.rows.map((r) => [r[1], r[3], r[4], r[5]])).toEqual([
      ['Invoice', '₹1,000.00', '—', '₹1,000.00 Dr'], ['Payment', '—', '₹1,000.00', '₹0.00'],
      ['Return', '—', '₹300.00', '₹300.00 Cr'], ['Paid back', '₹100.00', '—', '₹200.00 Cr'],
    ]);
    expect(shown.text).toContain('with returns, paid back ₹100.00');
    expect(shown.text).toContain('Outstanding₹200.00 Cr'); expect(shown.text).not.toContain('₹-');
    vi.stubGlobal('Blob', class { constructor(parts) { asked.csv = parts.join(''); } });
    vi.stubGlobal('URL', { createObjectURL: () => 'blob:x', revokeObjectURL() {} });
    const make = document.createElement.bind(document);
    vi.spyOn(document, 'createElement').mockImplementation((t) => Object.assign(make(t), { click() {} }));
    await shown.click('Export CSV');
    const lines = asked.csv.split('\n').map((l) => l.slice(1, -1).split('","'));
    expect(lines[0]).toEqual(['Date', 'Type', 'Reference', 'Debit', 'Credit', 'Balance']);
    expect(lines.slice(1).map((l) => [l[1], l[3], l[4], l[5]])).toEqual([
      ['Invoice', '1000.00', '', '1000.00'], ['Payment', '', '1000.00', '0.00'], ['Return', '', '300.00', '-300.00'], ['Paid back', '100.00', '', '-200.00'],
    ]);
  });

  it('a later collection taken back is a minus under Credit, and the columns add up to the closing balance', async () => {
    const row = (id, date, direction, amount, note) => ({ id, ref_type: 'SALE', ref_id: 'S-r', date, direction, amount, note });
    asked.of = {
      sales: [{ id: 'S-r', shopId: 'C06', date: '2026-12-01', created_at: '2026-12-01T10:00:00Z', totalAmount: 1000, paidAmount: 460, paymentMethod: 'CASH', paymentStatus: 'PARTIAL', status: 'COMPLETED' }],
      invoices: [], sales_returns: [], client_refunds: [], client_payments: [],
      account_transactions: [row('A1', '2026-12-01', 'IN', 400, 'POS sale'), row('A2', '2026-12-12', 'IN', 600, 'Collection on sale'), row('A3', '2026-12-17', 'OUT', 540, 'Collection reversed')],
    };
    try {
      const { rows, closing } = await open('C06', DEC);
      expect(rows.map((r) => [r[0], r[3], r[4], r[5]])).toEqual([
        ['2026-12-01', '₹1,000.00', '—', '₹1,000.00 Dr'], ['2026-12-01', '—', '₹400.00', '₹600.00 Dr'],
        ['2026-12-12', '—', '₹600.00', '₹0.00'], ['2026-12-17', '—', '-₹540.00', '₹540.00 Dr'],
      ]);
      expect(closing).toBe('₹540.00 Dr');
    } finally { asked.of = null; }
  });

  it('every amount in the CSV has two places, however the numbers add up', async () => {
    const bill = (id, total) => ({ id, shopId: 'C06', date: '2026-12-01', created_at: '2026-12-01T10:00:00Z', totalAmount: total, paidAmount: total, paymentMethod: 'CASH', paymentStatus: 'PAID', status: 'COMPLETED' });
    const on = (id, sale_id, amount) => ({ id, client_id: 'C06', date: '2026-12-02', created_at: '2026-12-02T10:00:00Z', amount, payment_method: 'CASH', notes: null, allocated_to: [{ sale_id, amount }] });
    // 100.1 - 70.1 is 29.999999999999986 in binary numbers, and 150.4 - 100.1 - 50.3 is a hair, not 0.
    asked.of = { sales: [bill('S-a', 100.1), bill('S-b', 150.4)], invoices: [], sales_returns: [], client_refunds: [], client_payments: [on('P1', 'S-a', 70.1), on('P2', 'S-b', 100.1), on('P3', 'S-b', 50.3)] };
    try {
      const shown = await open('C06', DEC);
      vi.stubGlobal('Blob', class { constructor(parts) { asked.csv = parts.join(''); } });
      vi.stubGlobal('URL', { createObjectURL: () => 'blob:x', revokeObjectURL() {} });
      const make = document.createElement.bind(document);
      vi.spyOn(document, 'createElement').mockImplementation((t) => Object.assign(make(t), { click() {} }));
      await shown.click('Export CSV');
      const lines = asked.csv.split('\n').slice(1).map((l) => l.slice(1, -1).split('","'));
      expect(lines.map((l) => l.slice(3))).toEqual([
        ['100.10', '', '100.10'], ['', '30.00', '70.10'], ['150.40', '', '220.50'],
        ['', '70.10', '150.40'], ['', '100.10', '50.30'], ['', '50.30', '0.00'],
      ]);
    } finally { asked.of = null; }
  });
});

describe('what it reads', () => {
  it('one customer only, of every date, and live refunds only', async () => {
    await open('C13', NOV);
    const last = Object.fromEntries(asked.reads.map(([t, f, n]) => [t, [f, n]]));
    expect(last).toEqual({
      clients: [{}, {}], sales: [{ shopId: 'C13' }, {}], invoices: [{ client_id: 'C13' }, {}], client_payments: [{ client_id: 'C13' }, {}],
      sales_returns: [{ client_id: 'C13' }, {}], client_refunds: [{ client_id: 'C13' }, { deleted_at: null }],
    });
    expect(asked.receipts.map((ids) => [...ids].sort())).toEqual([['S13a', 'S13b']]);
  });

  it.each(['sales', 'invoices', 'client_payments', 'sales_returns', 'client_refunds', 'cash book'])('no figure when %s cannot be read', async (table) => {
    asked.fail = table;
    try {
      const { text, rows } = await open('C13', ALL);
      expect(text).toContain('could not load');
      expect(text).not.toMatch(/₹|Export CSV|No data|Reading the account/);
      expect(rows).toEqual([]);
    } finally { asked.fail = null; }
    expect(asked.shadow).toEqual([]);
  });

  it('Retry reads everything again, the cash book rows too, and then the statement is there', async () => {
    asked.fail = 'cash book'; asked.again = [];
    let page;
    try { page = await open('C13', ALL); } finally { asked.fail = null; }
    await page.click('Retry');
    expect(asked.again.sort()).toEqual(['client_payments', 'client_refunds', 'clients', 'invoices', 'sales', 'sales_returns']);
    await page.click('This Year'); // the stand-in for the reader does not draw again by itself
    expect(asked.receipts).toHaveLength(2);
    expect(page.now()).toMatch(/Closing Balance₹/);
    expect(page.now()).not.toContain('could not load');
  });

  const nothingShown = async () => {
    const { rows, text, closing } = await open('C13', ALL);
    expect([rows, closing, asked.shadow]).toEqual([[], null, []]);
    expect(text).toContain('Reading the account');
    expect(text).not.toMatch(/₹|Export CSV|No data/);
  };
  it.each(['sales', 'invoices', 'client_payments', 'sales_returns', 'client_refunds', 'cash book'])('no figure, and nothing to export, while %s is still being read', async (table) => {
    asked.slow = table;
    try { await nothingShown(); } finally { asked.slow = null; }
  });

  it.each(['sales', 'invoices', 'client_payments', 'sales_returns', 'client_refunds'])('nor while the %s are still the last customer\'s', async (table) => {
    asked.of = { [table]: accounts[table].filter((r) => (r.shopId || r.client_id) !== 'C13') };
    try { await nothingShown(); } finally { asked.of = null; }
  });

  it('"Change" reads nothing until another customer is chosen', async () => {
    const page = await open('C13', ALL);
    asked.reads = [];
    await page.click('Change');
    expect(page.now()).toContain('Select a client above');
    expect(asked.reads.filter(([, f]) => Object.values(f).includes('none'))).toEqual([]);
    await page.click('Customer C06');
    expect(asked.reads.at(-1)[1]).toEqual({ client_id: 'C06' });
    expect(page.now()).toMatch(/Closing Balance₹200.00 Cr/);
  });

  it('the second opinion is asked about the account from the first day on', async () => {
    await open('C13', NOV);
    const [tenant, data, from, rows, win] = asked.shadow.at(-1);
    expect([tenant, data.client.id, from, rows.length, win.closing]).toEqual(['T1', 'C13', NOV.start, 3, 300]);
  });
});
