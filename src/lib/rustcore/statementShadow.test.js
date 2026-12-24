import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { describe, it, expect, beforeAll, beforeEach, afterEach, vi } from 'vitest';
import { buildClientStatement } from '../clientStatement';
import { ledgerWindow } from '../clientView';
import { supplierLedgerFor } from '../supplierOwed';
import { toCoreCustomer, compareCustomer, shadowCustomerStatement, toCoreSupplier, compareSupplier, shadowSupplierStatement } from './statementShadow';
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
    if (credit && !invoiced && !missing) sale.clientId = cid;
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
    const d = day(int(r, 0, 170)); let left = pick(r, [0, 0, 1, amount(r)]); let billTotal = 0;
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

describe('statements: the Rust core against the pages', () => {
  it('20,000 made-up customers', () => { expect(run(customers(20270101, 20000))).toEqual({}); }, 120000);
  it('3,000 with dates that carry a time', () => { expect(run(customers(20270102, 3000, { times: true }))).toEqual({}); }, 120000);
  it('3,000 with voided bills', () => { expect(run(customers(20270103, 3000, { voids: true }))).toEqual({}); }, 120000);
  it('3,000 with credit bills that have no invoice', () => { expect(run(customers(20270104, 3000, { missing: true }))).toEqual({}); }, 120000);
  it('20,000 made-up suppliers', () => { expect(run(suppliers(20270105, 20000))).toEqual({}); }, 120000);
});
