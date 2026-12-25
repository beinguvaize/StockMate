import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { describe, it, expect, beforeAll, beforeEach, afterEach, vi } from 'vitest';
import { buildClientStatement } from '../clientStatement';
import { ledgerWindow, money } from '../clientView';
import { supplierLedgerFor } from '../supplierOwed';
import { clientStatementRows } from '../../components/reports/clientStatementFigures';
import { toCoreReport, compareReport, shadowStatementReport, toCoreCustomer, compareCustomer, shadowCustomerStatement, toCoreSupplier, compareSupplier, shadowSupplierStatement } from './statementShadow';
import { shadowStats, shadowDifferences, FLAG_KEY, DEMO_TENANT_ID, __resetShadowForTests } from './shadow';
import { rng, pick, int } from './genBills';
import * as core from './pkg/bookledger_core_wasm.js';

const file = (p) => fileURLToPath(new URL(p, import.meta.url));
beforeAll(() => { core.initSync({ module: readFileSync(file('./pkg/bookledger_core_wasm_bg.wasm')) }); });

/**
 * Made-up shops. Each case first decides WHAT HAPPENED (goods sold, money
 * handed over, money paid back), in whole paise, and from that writes the rows
 * a shop's database would hold. The judge knows only what happened: the balance
 * at the end of a day is everything up to that day, added up. It reads none of
 * the rows, so it shares nothing with the page or with the core.
 */
const D0 = Date.UTC(2026, 6, 1);
const day = (n) => new Date(D0 + n * 864e5).toISOString().slice(0, 10);
const rs = (p) => p / 100;
const amount = (r) => pick(r, [int(r, 1, 5000) * 100, int(r, 100, 999999), int(r, 1, 99)]);

function judge(happened, days, from) {
  const upTo = (d) => happened.reduce((t, h) => (h.day <= d ? t + BigInt(h.p) : t), 0n);
  const on = happened.filter((h) => !from || h.day >= from);
  const sum = (kind) => Number(on.reduce((t, h) => (h.kind === kind ? t + BigInt(h.p) : t), 0n));
  const before = from ? happened.reduce((t, h) => (h.day < from ? t + BigInt(h.p) : t), 0n) : 0n;
  return {
    ends: days.map((d) => Number(upTo(d))),
    window: [Number(before), Number(upTo('9999')), sum('sold'), -sum('got') || 0, sum('back')],
  };
}
const dayNo = (d) => Number(d.slice(0, 10).replaceAll('-', ''));
/** The balance at the end of each day, from rows [day, ..., balance]. */
const endsOf = (rows, days) => { let at = 0; let bal = 0; return days.map((d) => { while (at < rows.length && rows[at][0] <= dayNo(d)) bal = rows[at++][4]; return bal; }); };

function customerCase(r, { voids = false, missing = false, times = false } = {}) {
  const cid = 'C1'; const happened = []; const sales = []; const invoices = []; const payments = []; const book = []; const returns = []; const refunds = [];
  const it2 = (d, kind, p) => happened.push({ day: d, kind, p: kind === 'got' ? -p : p });
  const bookKnown = r() < 0.6;
  const n = int(r, 1, 12);
  for (let i = 0; i < n; i += 1) {
    const d = day(int(r, 0, 170)); const total = amount(r); const credit = r() < 0.45; const id = `S${i}`;
    const dead = voids && r() < 0.2;
    const old = !dead && r() < 0.06; // its bill is no longer loaded, only the invoice
    const invoiced = old || (credit ? !(missing && r() < 0.3) : r() < 0.5);
    const counter = old ? total : credit ? 0 : pick(r, [total, total, 0, int(r, 0, total)]);
    let paid = counter;
    if (!dead) {
      it2(d, 'sold', total);
      if (counter) it2(d, 'got', counter);
      // Collected later, before every collection became a receipt: on the bill itself.
      if (!credit && !old && counter && counter < total && r() < 0.4) {
        const late = int(r, 1, total - counter); const on = day(int(r, 171, 180));
        paid += late; it2(bookKnown ? on : d, 'got', late);
        if (bookKnown) book.push({ id: `T${i}b`, ref_type: 'SALE', ref_id: id, date: on, amount: rs(late), note: 'Collection' });
      }
    }
    if (bookKnown && counter && !old) book.push({ id: `T${i}`, ref_type: 'SALE', ref_id: id, date: d, amount: rs(counter), note: '' });
    const sale = { id, shopId: cid, date: times && r() < 0.5 ? `${d}T09:30:00` : d, created_at: `${d}T04:00:00Z`, totalAmount: rs(total), paidAmount: rs(paid), paymentMethod: credit ? 'CREDIT' : pick(r, ['CASH', 'UPI', 'BANK']), paymentStatus: paid >= total ? 'PAID' : paid ? 'PARTIAL' : 'UNPAID', status: 'COMPLETED', customer: 'secret' };
    if (dead) Object.assign(sale, { voided_at: `${d}T10:00:00Z`, paymentStatus: 'VOIDED', status: 'VOIDED' });
    if (!old) sales.push(sale);
    if (invoiced) invoices.push({ id: `INV-${id}`, client_id: cid, sale_id: id, invoice_number: `INV-${i}`, invoice_date: d, created_at: sale.created_at, grand_total: rs(total), paid_amount: old ? 0 : rs(paid), payment_status: sale.paymentStatus === 'VOIDED' ? 'UNPAID' : sale.paymentStatus, status: dead ? 'CANCELLED' : 'DRAFT', sale });
    if (!dead && !old && r() < 0.2) { const back = int(r, 1, total); const on = day(int(r, 171, 185)); it2(on, 'got', back); returns.push({ id: `R${i}`, client_id: cid, sale_id: id, date: on, total_amount: rs(back) }); if (r() < 0.4) { it2(on, 'back', back); refunds.push({ id: `F${i}`, client_id: cid, amount: rs(back), date: on, method: 'CASH' }); } }
    if (dead && r() < 0.3) returns.push({ id: `R${i}`, client_id: cid, sale_id: id, date: d, total_amount: rs(1) });
  }
  // Receipts: the server spreads each over bills that still owe, the rest is an advance.
  for (let k = int(r, 0, 6); k > 0; k -= 1) {
    const p = amount(r); const on = day(int(r, 60, 190)); let left = p; const spread = [];
    for (const s of sales.filter((x) => !x.voided_at)) {
      const owes = Math.round(s.totalAmount * 100) - Math.round(s.paidAmount * 100); const put = Math.min(owes, left);
      if (put > 0) { left -= put; s.paidAmount = rs(Math.round(s.paidAmount * 100) + put); spread.push({ sale_id: s.id, amount: rs(put) }); const inv = invoices.find((x) => x.sale_id === s.id); if (inv) { inv.paid_amount = s.paidAmount; if (put === owes) inv.payment_status = 'PAID'; } }
    }
    it2(on, 'got', p); payments.push({ id: `P${k}`, client_id: cid, amount: rs(p), date: on, created_at: `${on}T05:00:00Z`, payment_method: 'CASH', allocated_to: pick(r, [spread, JSON.stringify(spread)]), notes: 'secret' });
  }
  const from = pick(r, [null, day(int(r, 0, 190))]);
  return { happened, from, data: { client: { id: cid, name: 'secret' }, sales, invoices, paymentHistory: payments, saleReceipts: book, salesReturns: returns, refunds } };
}

function supplierCase(r) {
  const happened = []; const purchases = []; const payments = []; const returns = []; const owes = [];
  const it2 = (d, kind, p) => happened.push({ day: d, kind, p: kind === 'got' ? -p : p });
  const bills = int(r, 1, 10);
  for (let i = 0; i < bills; i += 1) {
    const d = day(int(r, 0, 170)); let left = r() < 0.01 ? 1 : pick(r, [0, 0, amount(r)]); let billTotal = 0;
    for (let l = int(r, 1, 4); l > 0; l -= 1) {
      const total = amount(r); const paid = Math.min(left, total); left -= paid; billTotal += total;
      if (paid) it2(d, 'got', paid);
      const row = { id: `PUR-${i}-${l}`, bill_id: `B${i}`, supplier_id: 'V1', supplier_name: 'secret', date: d, created_at: `${d}T04:00:0${l}Z`, payment_type: 'CREDIT', total_amount: rs(total), paid_amount: rs(paid) };
      purchases.push(row); owes.push(row);
    }
    it2(d, 'sold', billTotal);
  }
  for (let k = int(r, 0, 6); k > 0; k -= 1) {
    const d = day(int(r, 100, 190)); const p = amount(r); let left = p; let slice = 0;
    const row = (id, amt, extra) => payments.push({ id, supplier_id: 'V1', date: d, created_at: `${d}T0${k}:00:00Z`, amount: rs(amt), ...extra });
    for (const b of r() < 0.8 ? owes : []) {
      const put = Math.min(Math.round(b.total_amount * 100) - Math.round(b.paid_amount * 100), left);
      if (put > 0) { left -= put; b.paid_amount = rs(Math.round(b.paid_amount * 100) + put); row(slice ? `SUPP-A${k}-${slice}` : `SUPP-A${k}`, put, { purchase_id: b.id }); slice += 1; }
    }
    if (left) row(`SUPP-B${k}`, left, {});
    it2(d, 'got', p);
  }
  for (let k = int(r, 0, 2); k > 0; k -= 1) { const d = day(int(r, 100, 190)); const p = amount(r); it2(d, 'got', p); returns.push({ id: `PR${k}`, supplier_id: 'V1', date: d, total_amount: rs(p) }); }
  return { happened, from: pick(r, [null, day(int(r, 0, 190))]), data: { purchases, purchaseReturns: returns, supplierPayments: payments } };
}

/** The Client Statement report: the bills of its dates only, with what is paid on each by now. */
function reportCase(r, { voids = false } = {}) {
  const happened = []; const sales = []; const invoices = [];
  for (let i = int(r, 1, 15); i > 0; i -= 1) {
    const d = day(int(r, 0, 30)); const total = amount(r); const paid = pick(r, [total, 0, int(r, 0, total)]); const dead = voids && r() < 0.2; const mine = r() < 0.9; const id = `S${i}`;
    if (mine && !dead) { happened.push({ day: d, kind: 'sold', p: total }); if (paid) happened.push({ day: d, kind: 'got', p: -paid }); }
    const cid = mine ? 'C1' : 'C2';
    sales.push({ id, ...pick(r, [{ shopId: cid }, { shopId: 'x', customerInfo: { id: cid } }]), date: r() < 0.3 ? `${d}T09:30:00` : d, totalAmount: rs(total), paidAmount: rs(paid), customer: 'secret', ...(dead && { voided_at: d, status: 'VOIDED' }) });
    if (r() < 0.5) invoices.push({ id: `INV-${id}`, client_id: cid, sale_id: id, date: d, grand_total: rs(total), paid_amount: rs(paid), status: dead ? 'CANCELLED' : 'DRAFT' });
  }
  return { happened, sales, invoices };
}
const reportPage = ({ sales, invoices }) => { const { ledgerRows, kpis } = clientStatementRows('C1', sales, invoices); return [ledgerRows, kpis]; };

const customerPage = ({ data, from }) => { const rows = buildClientStatement({ ...data, includeSettled: true }); return [rows, ledgerWindow(rows, from)]; };
function supplierPage({ data, from }) {
  const ledger = supplierLedgerFor({ id: 'V1', name: 'secret' }, data);
  // As pages/SupplierLedger works the window out; pinned to the source below.
  let opening = 0; if (from) ledger.rows.forEach((x) => { if (String(x.date) < from) opening = x.balance; });
  const seen = from ? ledger.rows.filter((x) => String(x.date) >= from) : ledger.rows;
  return [ledger, { opening, closing: ledger.closing, debit: seen.reduce((s, x) => s + x.debit, 0), credit: seen.reduce((s, x) => s + x.credit, 0) }];
}

function run(cases) {
  const n = {}; const odd = []; const coreWrong = []; let webWrong = 0; let rows = 0; let most = 0;
  for (const { c, mapped, reply, web, win, want, days } of cases) {
    const k = c.status === 'different' ? c.cls : c.status;
    n[k] = (n[k] || 0) + 1;
    if (!reply || k === 'unexplained') { odd.push({ c, input: mapped }); continue; }
    rows += reply.rows.length;
    const got = { ends: endsOf(reply.rows.map((x) => x.map(Number)), days), window: reply.window.map(Number) };
    if (JSON.stringify(got) !== JSON.stringify(want)) coreWrong.push({ got, want, input: mapped.input });
    const page = { ends: endsOf(web.map((x) => [dayNo(String(x.date)), 0, 0, 0, Math.round(x.balance * 100) || 0]), days), window: [win.opening, win.closing, win.debit, win.credit, win.paidBack || 0].map((v) => Math.round(v * 100) || 0) };
    if (JSON.stringify(page) !== JSON.stringify(want)) { webWrong += 1; most = Math.max(most, Math.abs(page.window[1] - want.window[1]) / 100); }
  }
  expect(coreWrong.slice(0, 1)).toEqual([]);
  expect(odd.slice(0, 1)).toEqual([]);
  return { ...n, rows, webWrong, closingOffByUpTo: most };
}
const daysOf = (happened) => [...new Set(happened.map((h) => h.day))].sort();
const customers = (seed, count, opts) => { const r = rng(seed); return Array.from({ length: count }, () => {
  const x = customerCase(r, opts); const mapped = toCoreCustomer(x.data, x.from); const [web, win] = customerPage(x); const days = daysOf(x.happened);
  return { c: compareCustomer(core, mapped, web, win), mapped, reply: mapped.input && JSON.parse(core.customer_statement(JSON.stringify(mapped.input))), web, win, want: judge(x.happened, days, x.from), days };
}); };
const suppliers = (seed, count) => { const r = rng(seed); return Array.from({ length: count }, () => {
  const x = supplierCase(r); const [ledger, win] = supplierPage(x); const mapped = toCoreSupplier(ledger, x.from); const days = daysOf(x.happened);
  return { c: compareSupplier(core, mapped, ledger.rows, win), mapped, reply: mapped.input && JSON.parse(core.supplier_statement(JSON.stringify(mapped.input))), web: ledger.rows, win, want: judge(x.happened, days, x.from), days };
}); };

const reports = (seed, count, opts) => { const r = rng(seed); return Array.from({ length: count }, () => {
  const x = reportCase(r, opts); const mapped = toCoreReport('C1', x.sales, x.invoices); const [web, kpis] = reportPage(x); const days = daysOf(x.happened);
  const win = { opening: 0, closing: kpis.outstanding, debit: kpis.billed, credit: kpis.paid };
  return { c: compareReport(core, mapped, web, kpis), mapped, reply: mapped.input && JSON.parse(core.customer_statement(JSON.stringify(mapped.input))), web, win, want: judge(x.happened, days, null), days };
}); };

describe('statements: the Rust core against the pages', () => {
  it('20,000 made-up customers', () => { expect(run(customers(20270101, 20000))).toEqual({ same: 19756, 'statement-zero-row': 244, rows: 286050, webWrong: 0, closingOffByUpTo: 0 }); }, 120000);
  it('3,000 with dates that carry a time', () => { expect(run(customers(20270102, 3000, { times: true }))).toEqual({ same: 2132, 'statement-day-order': 846, 'statement-zero-row': 21, 'statement-minus-zero': 1, rows: 42824, webWrong: 0, closingOffByUpTo: 0 }); }, 120000);
  it('3,000 with voided bills', () => { expect(run(customers(20270103, 3000, { voids: true }))).toEqual({ same: 2960, 'statement-zero-row': 39, 'statement-minus-zero': 1, rows: 35950, webWrong: 0, closingOffByUpTo: 0 }); }, 120000);
  it('3,000 with credit bills that have no invoice', () => { expect(run(customers(20270104, 3000, { missing: true }))).toEqual({ same: 2947, 'statement-zero-row': 52, 'statement-minus-zero': 1, rows: 43296, webWrong: 0, closingOffByUpTo: 0 }); }, 120000);
  it('20,000 made-up suppliers', () => { expect(run(suppliers(20270105, 20000))).toEqual({ same: 18971, 'supplier-one-paisa': 993, 'statement-minus-zero': 36, rows: 191689, webWrong: 993, closingOffByUpTo: 0.02 }); }, 120000);
});

describe('the Client Statement report: the Rust core against the report', () => {
  it('20,000 made-up reports', () => { expect(run(reports(20270106, 20000))).toEqual({ same: 20000, rows: 239479, webWrong: 0, closingOffByUpTo: 0 }); }, 120000);
  it('3,000 with voided bills', () => { expect(run(reports(20270107, 3000, { voids: true }))).toEqual({ same: 3000, rows: 29343, webWrong: 0, closingOffByUpTo: 0 }); }, 120000);
  it('a wrong figure is not explained away; the report asks once all is read', async () => {
    const x = reportCase(rng(2)); const [rows, kpis] = reportPage(x); const mapped = toCoreReport('C1', x.sales, x.invoices);
    expect(compareReport(core, mapped, rows, { ...kpis, paid: kpis.paid + 1 })).toMatchObject({ cls: 'unexplained', fields: ['windowCredit'] });
    expect(JSON.stringify(mapped.input)).not.toMatch(/secret|INV|S\d/);
    const m = new Map([[FLAG_KEY, '1']]); const storage = { getItem: (k) => m.get(k) ?? null, setItem: (k, v) => m.set(k, String(v)), removeItem: (k) => m.delete(k) };
    __resetShadowForTests();
    expect(await shadowStatementReport('another-shop', 'C1', x.sales, x.invoices, rows, kpis, { storage, loadCore: () => core })).toEqual({ status: 'off' });
    await shadowStatementReport(DEMO_TENANT_ID, 'C1', x.sales, x.invoices, rows, kpis, { storage, loadCore: () => core });
    expect(shadowStats(storage).where['client-statement-report']).toMatchObject({ compared: 1, same: 1 });
    await expect(shadowStatementReport(DEMO_TENANT_ID, null, null, null, null, null, { storage, loadCore: () => core })).resolves.toBeTruthy();
    const src = readFileSync(file('../../components/reports/ClientStatementReport.jsx'), 'utf8');
    expect(src).toContain('const statementRead = !!clientId && !loading && !rdErr2 && !rdErr3;');
    expect(src).toContain('if (statementRead) shadowStatementReport(');
  });
});

it('the report and the core date an invoice the same way, by its invoice date', () => {
  const sales = [];
  const invoices = [
    { id: 'I1', client_id: 'C1', sale_id: 'S1', date: '2026-11-01', invoice_date: '2026-11-09', grand_total: 10, paid_amount: 0 },
    { id: 'I2', client_id: 'C1', sale_id: 'S2', date: '2026-11-05', invoice_date: null, grand_total: 20, paid_amount: 0 },
  ];
  const [rows, kpis] = reportPage({ sales, invoices });
  const mapped = toCoreReport('C1', sales, invoices);
  expect(mapped.input.sales.map((r) => r[0])).toEqual([20261109, 20261105]);
  expect(compareReport(core, mapped, rows, kpis).status).toBe('same');
});

it('a balance a hair below 0 is written with a minus sign', () => { expect([money(-1e-12), money(0)]).toEqual(['−₹0', '₹0']); });

describe('what the core is given', () => {
  const sale = { id: 'secret-1', shopId: 'C1', date: '2026-11-03T10:00:00', totalAmount: 100.5, paidAmount: 40, paymentMethod: 'CASH' };
  const data = {
    client: { id: 'C1', name: 'secret' }, sales: [sale, { ...sale, id: 'other', shopId: 'C2' }],
    invoices: [{ client_id: 'C1', sale_id: 'secret-1', invoice_date: '2026-11-03', grand_total: 100.5, paid_amount: 40, payment_status: 'PARTIAL', status: 'DRAFT' }],
    paymentHistory: [{ amount: 15, date: '2026-11-04', allocated_to: [{ sale_id: 'secret-1', amount: 10 }] }],
    saleReceipts: [{ ref_id: 'secret-1', date: '2026-11-03', amount: 30 }, { ref_id: 'other', date: '2026-11-03', amount: 1 }],
    salesReturns: [{ client_id: 'C1', date: '2026-11-05', total_amount: 5 }], refunds: [{ client_id: 'C1', date: '2026-11-05', amount: 5 }],
  };
  it('numbers and days only', () => {
    expect(toCoreCustomer(data, '2026-11-01').input).toEqual({
      from: 20261101, sales: [[20261103, 10050, 4000, 1000, 0, 1, 20261103, 3000]], invoices: [[20261103, 10050, 4000, 0, 1, 0]],
      returns: [[20261105, 500]], receipts: [[20261104, 1500]], refunds: [[20261105, 500]],
    });
  });
  it('what it cannot take is skipped with a reason', () => {
    const with_ = (over) => toCoreCustomer({ ...data, ...over }).skip;
    expect([
      with_({ sales: [{ ...sale, totalAmount: 1.234 }] }), with_({ sales: [{ ...sale, date: null }] }), with_({ sales: [{ ...sale, shopId: 'C2' }] }), with_({ sales: [{ ...sale, paymentMethod: null }] }),
      toCoreSupplier({ bills: [], payments: [{ id: 'p', purchase_id: 'gone', date: '2026-11-01', amount: 1 }] }).skip,
    ]).toEqual(['amount', 'date', 'other-customer', 'method', 'payment-without-bill']);
  });
  it('a wrong figure on the page is not explained away', () => {
    const [rows, win] = customerPage({ data, from: null });
    expect(compareCustomer(core, toCoreCustomer(data), rows, win).status).toBe('same');
    const off = rows.map((x, i) => (i === 1 ? { ...x, balance: x.balance + 7 } : x));
    expect(compareCustomer(core, toCoreCustomer(data), off, win)).toMatchObject({ cls: 'unexplained', fields: ['row:1:balance'] });
  });
});

describe('the switch', () => {
  const memory = (init = {}) => { const m = new Map(Object.entries(init)); return { getItem: (k) => m.get(k) ?? null, setItem: (k, v) => m.set(k, String(v)), removeItem: (k) => m.delete(k) }; };
  let warn;
  beforeEach(() => { __resetShadowForTests(); warn = vi.spyOn(console, 'warn').mockImplementation(() => {}); });
  afterEach(() => warn.mockRestore());
  it('the core is not loaded when off; counted under its page when on; nothing personal kept; bad input never throws', async () => {
    const load = vi.fn(() => core); const on = memory({ [FLAG_KEY]: '1' }); const r = rng(1); const x = customerCase(r); const [rows, win] = customerPage(x);
    const call = (t, storage) => shadowCustomerStatement(t, x.data, x.from, rows, win, { storage, loadCore: load });
    expect(await call('another-shop', on)).toEqual({ status: 'off' });
    expect(await call(DEMO_TENANT_ID, memory())).toEqual({ status: 'off' });
    expect(load).not.toHaveBeenCalled();
    expect((await call(DEMO_TENANT_ID, on)).status).toBe('same');
    expect(shadowStats(on).where['customer-statement']).toMatchObject({ compared: 1, same: 1 });
    await shadowCustomerStatement(DEMO_TENANT_ID, x.data, x.from, rows, { ...win, closing: 1e6 }, { storage: on, loadCore: load });
    const kept = JSON.stringify(shadowDifferences(on));
    expect(kept).toContain('closing');
    expect(kept).not.toMatch(/secret|INV-|S0/);
    const [ledger, w] = supplierPage(supplierCase(r));
    await shadowSupplierStatement(DEMO_TENANT_ID, ledger, null, { ...w, opening: 5 }, { storage: on, loadCore: load });
    expect(shadowStats(on).where['supplier-statement']).toMatchObject({ compared: 1, different: 1 });
    expect(JSON.stringify(shadowDifferences(on))).not.toMatch(/secret|PUR-|SUPP-/);
    await expect(shadowCustomerStatement(DEMO_TENANT_ID, null, null, null, null, { storage: on, loadCore: load })).resolves.toBeTruthy();
    await expect(shadowSupplierStatement(DEMO_TENANT_ID, null, null, null, { storage: on, loadCore: load })).resolves.toBeTruthy();
  });
  it('the pages ask it once everything is read, and never wait for it', () => {
    const page = (p) => readFileSync(file(`../../pages/${p}`), 'utf8');
    expect(page('ClientSettlement.jsx')).toContain('if (statementRead) shadowCustomerStatement(');
    expect(page('ClientSettlement.jsx')).toContain('const statementRead = !!client && !loading && historyLoaded && refundsLoaded;');
    const supplier = page('SupplierLedger.jsx');
    expect(supplier).toContain('if (ledgerRead) shadowSupplierStatement(');
    // supplierPage above is this page's window.
    for (const s of ['ledgerRows.forEach(r => { if (String(r.date) < rangeStart) bal = r.balance; });', 'ledgerRows.filter(r => String(r.date) >= rangeStart)', 'debit:  inRange.reduce((s, r) => s + r.debit, 0)', 'credit: inRange.reduce((s, r) => s + r.credit, 0)']) expect(supplier).toContain(s);
  });
});
