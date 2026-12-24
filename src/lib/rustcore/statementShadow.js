/**
 * The Rust core as a silent second opinion on a statement: a customer's account
 * page (lib/clientStatement, lib/clientView ledgerWindow) and a supplier's
 * ledger page (lib/bills buildSupplierLedger, lib/supplierOwed), row by row,
 * with the balance after each, against the same rule on whole paise
 * (desktop-rs/core/src/statement.rs).
 *
 * Taken from the page as given: which purchase rows make one bill, and which
 * payment rows were one payment (lib/bills).
 *
 * And the Client Statement report (components/reports/clientStatementFigures),
 * which has rules of its own: only the bills of the chosen dates, everything paid
 * on a bill on the bill's day, no returns, advances or balance brought forward.
 *
 * Same promises and the same switch as shadow.js: the demo shop and the browser
 * flag only, fire and forget, never throws, shows nothing, changes nothing,
 * calls no server.
 */
import { shadowEnabled, runShadow, coreUsable, exactScaled } from './shadow';
import { browserStorage } from './flag';
import { allocationsOf } from '../clientStatement';
import { amountOf, paidOf, paymentRootResolver } from '../bills';
import { isCountableSale } from '../../components/reports/reportUtils';

const paise = (n) => Math.round((Number(n) || 0) * 100) || 0;
const same = (a, b) => String(a ?? '') === String(b);
const upper = (v) => String(v || '').toUpperCase();

class Skip extends Error {}
const skip = (reason) => { throw new Skip(reason); };
const money = (v) => exactScaled(v || 0, 100) ?? skip('amount');
/** '2026-11-03', or a time on that day, as 20261103. */
const dayOf = (...dates) => {
  const m = /^(\d{4})-(\d\d)-(\d\d)/.exec(String(dates.find(Boolean) ?? ''));
  return m ? Number(m[1] + m[2] + m[3]) : skip('date');
};
/** Runs `map`; a figure or a day the core cannot take makes it { skip: reason }. */
function mapping(map) {
  try { return map(); } catch (e) { if (e instanceof Skip) return { skip: e.message }; throw e; }
}
/** Does a date carry a time? The page sorts those after the plain ones of their day. */
const timed = (dates) => dates.some((d) => String(d ?? '').length > 10);

/**
 * What the account page has, as the core's JSON, or { skip: reason }.
 * @param data  { client, sales, invoices, paymentHistory, saleReceipts, salesReturns, refunds }
 * @param from  the first day on screen ('2026-11-01'), or null for all
 */
export function toCoreCustomer({ client, sales, invoices, paymentHistory, saleReceipts, salesReturns, refunds }, from = null) {
  return mapping(() => {
    const cid = String(client?.id ?? '');
    const isMine = (s) => same(s.shopId, cid) || same(s.clientId, cid);
    const gone = (s) => !!(s.voided_at || s.deleted_at);
    const byId = new Map((sales || []).map((s) => [String(s.id), s]));
    const mine = (sales || []).filter((s) => isMine(s) && !s.deleted_at);
    const place = new Map(mine.map((s, n) => [String(s.id), n]));
    const bills = (invoices || []).filter((i) => same(i.client_id, cid) && !i.deleted_at);
    const receipts = paymentHistory || [];
    const onReceipts = new Map();
    for (const a of receipts.flatMap(allocationsOf)) onReceipts.set(a.saleId, (onReceipts.get(a.saleId) || 0) + money(a.amount));
    const taken = new Map();
    for (const t of saleReceipts || []) {
      const id = String(t?.ref_id);
      if (!place.has(id) || upper(t.ref_type || 'SALE') !== 'SALE') continue;
      taken.set(id, [...(taken.get(id) || []), dayOf(t.date), money(t.amount)]);
    }
    const input = {
      from: from ? dayOf(from) : 0,
      sales: mine.map((s) => [
        dayOf(s.date, s.created_at), money(s.totalAmount), money(s.paidAmount), onReceipts.get(String(s.id)) || 0,
        upper(s.paymentMethod) === 'CREDIT' ? 1 : 0, gone(s) ? 0 : 1, ...(taken.get(String(s.id)) || []),
      ]),
      invoices: bills.map((i) => {
        const sale = byId.get(String(i.sale_id ?? ''));
        if (sale && !place.has(String(sale.id))) skip('other-customer');
        if (sale && !sale.paymentMethod) skip('method');
        return [
          dayOf(i.invoice_date, i.created_at), money(i.grand_total), money(i.paid_amount),
          upper(i.payment_status) === 'PAID' && !Number(i.paid_amount) ? 1 : 0,
          upper(i.status) === 'CANCELLED' ? 0 : 1, sale ? place.get(String(sale.id)) : -1,
        ];
      }),
      returns: (salesReturns || [])
        .filter((r) => same(r.client_id, cid) && !r.deleted_at && !(byId.has(String(r.sale_id)) && gone(byId.get(String(r.sale_id)))))
        .map((r) => [dayOf(r.date, r.created_at), money(r.total_amount)]),
      receipts: receipts.map((p) => [dayOf(p.date, p.created_at), money(p.amount)]),
      refunds: (refunds || []).filter((f) => f && same(f.client_id, cid) && !f.deleted_at).map((f) => [dayOf(f.date, f.created_at), money(f.amount)]),
    };
    // The page finds a credit bill without an invoice by its clientId alone.
    const invoiced = new Set(input.invoices.map((i) => i[5]));
    return {
      input,
      missed: input.sales.flatMap((s, n) => (s[4] && !invoiced.has(n) && !same(mine[n].clientId, cid) ? [n] : [])),
      timed: timed([...mine.map((s) => s.date || s.created_at), ...bills.map((i) => i.invoice_date), ...receipts.map((p) => p.date || p.created_at)]),
    };
  });
}

/**
 * The supplier page's ledger (supplierLedgerFor's answer) as the core's JSON,
 * or { skip: reason }.
 */
export function toCoreSupplier({ bills = [], payments = [], supplierReturns = [], onAccountPayments = [] }, from = null) {
  return mapping(() => {
    const place = new Map(bills.flatMap((b, n) => b.lines.map((l) => [String(l.id), n])));
    const rootOf = paymentRootResolver([...payments, ...onAccountPayments]);
    const roots = new Map();
    const handover = (p) => { const r = rootOf(p); if (!roots.has(r)) roots.set(r, roots.size); return roots.get(r); };
    const dated = (r, amount) => [dayOf(r.date), money(amount)];
    return {
      input: {
        from: from ? dayOf(from) : 0,
        bills: bills.map((b) => [dayOf(b.date), ...b.lines.flatMap((l) => [money(amountOf(l)), money(paidOf(l))])]),
        linked: payments.filter((p) => p.purchase_id).map((p) => [
          ...dated(p, p.amount), place.get(String(p.purchase_id)) ?? skip('payment-without-bill'), handover(p),
        ]),
        returns: supplierReturns.map((r) => dated(r, r.total_amount)),
        on_account: onAccountPayments.map((p) => dated(p, p.amount)),
      },
      billLines: bills.map((b) => b.lines), // for compareSupplier only, never kept
      timed: timed([...bills, ...payments, ...supplierReturns].map((r) => r.date)),
    };
  });
}

/**
 * What the Client Statement report has read for its dates, as the core's JSON,
 * or { skip: reason }. Each bill is given once, as a sale with nothing on
 * receipts: the report puts all of its paid amount on the bill's day.
 * @param sales  as read, voided ones too: they tell a voided bill's invoice
 */
export function toCoreReport(clientId, sales, invoices) {
  return mapping(() => {
    const invoiced = new Set((invoices || []).map((i) => i.sale_id).filter(Boolean));
    const gone = new Set((sales || []).filter((s) => !isCountableSale(s)).map((s) => s.id));
    const alone = (sales || []).filter((s) => same(s.customerInfo?.id || s.shopId, clientId) && !invoiced.has(s.id) && !gone.has(s.id));
    const bills = (invoices || []).filter((i) => same(i.client_id, clientId));
    const row = (r, total, paid, live) => [dayOf(r.date), money(total), money(paid), 0, 0, live];
    return {
      input: {
        from: 0,
        sales: [
          ...alone.map((s) => row(s, s.totalAmount, s.paidAmount, 1)),
          ...bills.map((i) => row(i, i.grand_total, i.paid_amount, gone.has(i.sale_id) ? 0 : 1)),
        ],
        invoices: [], returns: [], receipts: [], refunds: [],
      },
      noMinusZero: true, // formatCurrency writes a hair below 0 as 0.00
    };
  });
}

const COLUMNS = ['day', 'debit', 'credit', 'paidBack', 'balance'];
const TOTALS = ['opening', 'closing', 'windowDebit', 'windowCredit', 'windowPaidBack'];
const MOST = 20; // figures kept of a difference: a statement can be hundreds of rows

function ask(fn, input) {
  const reply = JSON.parse(fn(JSON.stringify(input)));
  if (reply?.ok !== true) throw Object.assign(new Error('refused'), { reply });
  return { rows: reply.rows.map((r) => r.map(Number)), window: reply.window.map(Number) };
}

/** The page's rows and totals the core's way: days, and paise. */
const shown = (rows, win) => ({
  rows: rows.map((r) => [dayOf(r.date, r.created_at), paise(r.debit), paise(r.credit), paise(r.paidBack), paise(r.balance)]),
  window: [win.opening, win.closing, win.debit, win.credit, win.paidBack].map(paise),
});

function differences(web, rust) {
  const out = { fields: [], web: {}, core: {} };
  const add = (k, w, c) => { if (w !== c && out.fields.length < MOST) { out.fields.push(k); out.web[k] = w; out.core[k] = c; } };
  add('rows', web.rows.length, rust.rows.length);
  TOTALS.forEach((k, i) => add(k, web.window[i], rust.window[i]));
  if (web.rows.length === rust.rows.length) web.rows.forEach((r, n) => COLUMNS.forEach((k, i) => add(`row:${n}:${k}`, r[i], rust.rows[n][i])));
  return out;
}

/** The same rows on every day, only in another order within one, and the same totals; the page's own balances follow its order. */
function sameDays(web, rust) {
  let at = 0;
  if (web.rows.some(([, debit, credit, back, balance]) => (at += debit + back - credit) !== balance)) return false;
  const sorted = (rows) => JSON.stringify(rows.map((r) => r.slice(0, 4).join()).sort());
  return String(web.window) === String(rust.window) && sorted(web.rows) === sorted(rust.rows);
}

/** @param explain  what the page does otherwise, known: { cls, input } with that put in, or null */
function compare(fn, mapped, rows, win, explain) {
  if (mapped.skip) return { status: 'skipped', reason: mapped.skip };
  try {
    // A bill paid whole by receipts can be left with a hair above 0 of its own,
    // which the page then lists as a payment of 0.
    const real = rows.filter((r) => !(r.credit && paise(r.credit) === 0));
    const web = shown(real, win);
    const rust = ask(fn, mapped.input);
    const d = differences(web, rust);
    if (!d.fields.length && real.length < rows.length) return { status: 'different', fields: ['rows'], web: { rows: rows.length }, core: { rows: real.length }, cls: 'statement-zero-row' };
    if (!d.fields.length) {
      // Equal to the paisa. But a balance that should be 0 can be a hair below
      // it, and the page then writes a minus sign in front of the 0.
      const below = !mapped.noMinusZero && [...rows.map((r) => r.balance), win.opening, win.closing].some((b) => b < 0 && paise(b) === 0);
      return below ? { status: 'different', fields: ['minus-zero'], web: { 'minus-zero': 1 }, core: { 'minus-zero': 0 }, cls: 'statement-minus-zero' } : { status: 'same', ...d };
    }
    const why = explain();
    const again = why ? ask(fn, why.input) : rust;
    if (why && !differences(web, again).fields.length) return { status: 'different', ...d, cls: why.cls };
    return { status: 'different', ...d, cls: mapped.timed && sameDays(web, again) ? 'statement-day-order' : 'unexplained' };
  } catch (e) {
    if (e.reply) return { status: 'core-error', error: e.reply.error || null };
    throw e;
  }
}

export function compareCustomer(core, mapped, rows, win) {
  return compare(core.customer_statement, mapped, rows, win, () => {
    const { input, missed } = mapped;
    const voided = input.sales.some((s) => !s[5]) || input.invoices.some((i) => !i[4]);
    if (!voided && !missed.length) return null;
    // As the page has it: voided bills counted, the credit bills it cannot find left out.
    const place = new Map(input.sales.map((s, n) => n).filter((n) => !missed.includes(n)).map((n, at) => [n, at]));
    return {
      cls: voided ? 'statement-voided-bill' : 'statement-credit-bill-missing',
      input: {
        ...input,
        sales: input.sales.filter((s, n) => place.has(n)).map((s) => s.with(5, 1)),
        invoices: input.invoices.map((i) => i.with(4, 1).with(5, place.get(i[5]) ?? -1)),
      },
    };
  });
}

export function compareSupplier(core, mapped, rows, win) {
  return compare(core.supplier_statement, mapped, rows, win, () => {
    // The page leaves out exactly one paisa paid at the bill (atBill > 0.01).
    const { input, billLines } = mapped;
    const credited = new Map(rows.flatMap((r) => (r.kind === 'BILL' ? [[r.bill.lines, paise(r.credit)]] : [])));
    const bills = input.bills.map((b, n) => {
      const paid = b.slice(1).reduce((t, v, i) => t + (i % 2 ? v : 0), 0);
      const linked = input.linked.reduce((t, p) => t + (p[2] === n ? p[1] : 0), 0);
      return paid - linked === 1 && credited.get(billLines[n]) === 0 ? b.with(2, b[2] - 1) : b;
    });
    return bills.some((b, n) => b !== input.bills[n]) ? { cls: 'supplier-one-paisa', input: { ...input, bills } } : null;
  });
}

/** @param kpis  the report's { billed, paid, outstanding } */
export function compareReport(core, mapped, rows, kpis) {
  const win = { opening: 0, closing: kpis?.outstanding, debit: kpis?.billed, credit: kpis?.paid, paidBack: 0 };
  return compare(core.customer_statement, mapped, rows, win, () => {
    const { input } = mapped;
    // The invoice of a voided bill is still on the report.
    return input.sales.some((s) => !s[5]) ? { cls: 'statement-voided-bill', input: { ...input, sales: input.sales.map((s) => s.with(5, 1)) } } : null;
  });
}

function check(where, tenantId, map, compareWith, deps) {
  try {
    const storage = 'storage' in deps ? deps.storage : browserStorage();
    if (!coreUsable() || !shadowEnabled(tenantId, storage)) return Promise.resolve({ status: 'off' });
    const mapped = map(); // copied now
    return runShadow(where, storage, deps, mapped.input || mapped, (core) => compareWith(core, mapped)); // kept: numbers and days only
  } catch {
    return Promise.resolve({ status: 'failed' });
  }
}

/** Fire and forget: the account page has its rows (`rows`) and its window over them (`win`). */
export function shadowCustomerStatement(tenantId, data, from, rows, win, deps = {}) {
  return check('customer-statement', tenantId, () => toCoreCustomer(data, from), (core, mapped) => compareCustomer(core, mapped, rows, win), deps);
}

/** Fire and forget: the supplier page has its ledger (`ledger`) and its window over it. */
export function shadowSupplierStatement(tenantId, ledger, from, win, deps = {}) {
  return check('supplier-statement', tenantId, () => toCoreSupplier(ledger, from), (core, mapped) => compareSupplier(core, mapped, ledger.rows, win), deps);
}

/** Fire and forget: the Client Statement report has its rows and its three totals (`kpis`). */
export function shadowStatementReport(tenantId, clientId, sales, invoices, rows, kpis, deps = {}) {
  return check('client-statement-report', tenantId, () => toCoreReport(clientId, sales, invoices), (core, mapped) => compareReport(core, mapped, rows, kpis), deps);
}
