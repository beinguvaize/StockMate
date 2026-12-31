/**
 * The Rust core as a silent second opinion on Customer ageing (Reports,
 * lib/receivableAging): how old each unpaid bill is, its age group, and what
 * each customer and everybody owes, against the same rule on whole numbers
 * (desktop-rs/core/src/ageing.rs). What is unpaid on each bill is the server's
 * (get_unpaid_sales) and is taken as given.
 *
 * The same for the age bands and the overdue part of each balance on the Clients
 * list (lib/overdue), and for supplier ageing (reports/apAgingFigures) where bills
 * are listed; without any, that report goes by the suppliers' balances and there
 * is nothing to compare. Which bills are left out, and which supplier
 * each is added up under, is taken from the page as given.
 *
 * Same promises and the same switch as shadow.js: the demo shop and the browser
 * flag only, fire and forget, never throws, shows nothing, changes nothing,
 * calls no server.
 */
import { shadowEnabled, runShadow, coreUsable, exactScaled } from './shadow';
import { browserStorage } from './flag';
import { billDaysOld } from '../overdue';
import { supplierLabel } from '../../components/reports/apAgingFigures';
import { supplierOf, sharedNames } from '../supplierMatch';
import { daysBetween } from '../../utils/financialCalculations';
import { parseLocalDate } from '../utils';

const GROUPS = ['0-30', '31-60', '61-90', '91-120', '120+'];
const FIELDS = ['total', ...GROUPS, 'bills', 'oldest'];
const paise = (n) => Math.round((Number(n) || 0) * 100) || 0;
const dayOf = (d) => { const m = /^(\d{4})-(\d\d)-(\d\d)/.exec(String(d ?? '')); return m ? Number(m[1] + m[2] + m[3]) : null; };
const nameOf = (b) => b.client_id || `name:${b.client_name}`;

/** What the report was given, as the core's JSON, or { skip: reason }. */
export function toCoreAgeing(unpaid, clients, today) {
  const who = new Map();
  const bills = (unpaid || []).map((b) => {
    if (!who.has(nameOf(b))) who.set(nameOf(b), who.size);
    return [dayOf(b.sale_date), who.get(nameOf(b)), exactScaled(b.unpaid || 0, 10000)];
  });
  const owed = (clients || []).map((c) => exactScaled(c.outstanding_balance || 0, 100));
  const day = dayOf(today);
  if (day == null || bills.some((b) => b[0] == null)) return { skip: 'date' };
  if (owed.includes(null) || bills.some((b) => b[2] == null)) return { skip: 'amount' };
  return {
    input: { today: day, customers: who.size, bills },
    outstanding: owed.reduce((t, n) => t + n, 0),
    who: [...who.keys()], ids: (unpaid || []).map((b) => b.sale_id), // for compareAgeing only, never kept
  };
}

/** [total, 0-30, 31-60, 61-90, 91-120, 121-150, over 150, bills, oldest, overdue] a customer, and for all. */
function ask(core, input) {
  const reply = JSON.parse(core.receivable_ageing(JSON.stringify(input)));
  if (reply?.ok !== true) throw Object.assign(new Error('refused'), { reply });
  return { customers: reply.customers.map((c) => c.map(Number)), all: reply.all.map(Number) };
}

function figures(core, { outstanding }, input) {
  // This report has one group for everything over 120 days.
  const joined = (c) => [...c.slice(0, 5), c[5] + c[6], c[7], c[8]];
  const reply = ask(core, input);
  const all = joined(reply.all);
  return Object.fromEntries([
    ...reply.customers.flatMap((c, n) => FIELDS.map((k, i) => [`customer:${n}:${k}`, joined(c)[i]])),
    ['total', all[0]], ...GROUPS.map((g, i) => [g, all[i + 1]]),
    ['over30', all[0] - all[1]], ['over90', all[4] + all[5]],
    ['outstanding', outstanding], ['difference', all[0] - outstanding],
  ]);
}

/** @param aging  buildAging's answer */
export function compareAgeing(core, mapped, aging) {
  if (mapped.skip) return { status: 'skipped', reason: mapped.skip };
  try {
    const byName = new Map(aging.customers.map((c) => [nameOf(c), c]));
    const plain = (k, v) => (k === 'bills' || k === 'oldest' ? v : paise(v));
    const web = Object.fromEntries([
      ...mapped.who.flatMap((name, n) => FIELDS.map((k) => [`customer:${n}:${k}`, plain(k, byName.get(name)?.[k])])),
      ['total', paise(aging.total)], ...GROUPS.map((g) => [g, paise(aging.totals[g])]),
      ...['over30', 'over90', 'outstanding', 'difference'].map((k) => [k, paise(aging[k])]),
    ]);
    const differ = (rust) => Object.keys(web).filter((k) => web[k] !== rust[k]);
    const rust = figures(core, mapped, mapped.input);
    const fields = differ(rust).slice(0, 20); // a shop can have hundreds of customers
    if (!fields.length) return { status: 'same', fields };
    const only = (o) => Object.fromEntries(fields.map((k) => [k, o[k]]));
    // Half a paisa that the binary number put a hair below: with the page's own
    // rounding of those bills put in, everything else agrees.
    const shown = new Map(aging.bills.map((b) => [b.sale_id, paise(b.unpaid)]));
    const bills = mapped.input.bills.map((b, n) => (b[2] % 100 === 50 && b[2] - shown.get(mapped.ids[n]) * 100 === 50 ? b.with(2, b[2] - 50) : b));
    const cls = differ(figures(core, mapped, { ...mapped.input, bills })).length ? 'unexplained' : 'ageing-half-paisa';
    return { status: 'different', fields, web: only(web), core: only(rust), cls };
  } catch (e) {
    if (e.reply) return { status: 'core-error', error: e.reply.error || null };
    throw e;
  }
}

/** Fire and forget: the report has its figures (`aging`) from the server's rows. */
export function shadowAgeing(tenantId, unpaid, clients, today, aging, deps = {}) {
  return check('ageing', tenantId, () => toCoreAgeing(unpaid, clients, today), (core, mapped) => compareAgeing(core, mapped, aging), deps);
}

// ── The Clients list and supplier ageing ────────────────────────────────────

const DAY = 864e5;
const TERMS = 30; // days a supplier bill has before it is due
const e4 = (v) => exactScaled(v || 0, 10000);
const localDay = (d) => d.getFullYear() * 10000 + (d.getMonth() + 1) * 100 + d.getDate();

/**
 * Bills as the core's rows. Two of the pages' ways are kept beside them, for the
 * comparison only: the day a page counts from, where that is another day (it
 * counts whole 24 hours, so a bill dated with a time can be a day younger).
 */
function rowsOf(bills, now, ageOnPage) {
  const at = new Date(now);
  const rows = bills.map((b) => [dayOf(b.date), b.who, b.unpaid]);
  const pageRows = rows.map((r, n) => {
    const age = Math.max(0, ageOnPage(bills[n].date));
    const calendar = Math.round((new Date(at.getFullYear(), at.getMonth(), at.getDate()) - parseLocalDate(bills[n].date)) / DAY);
    return age === Math.max(0, calendar) ? r : r.with(0, localDay(new Date(at.getFullYear(), at.getMonth(), at.getDate() - age)));
  });
  return { rows, pageRows, today: localDay(at) };
}
const badRows = (bills) => (bills.some((b) => dayOf(b.date) == null) ? 'date' : bills.some((b) => b.unpaid == null) ? 'amount' : null);
const less = (total, paid) => (total == null || paid == null ? null : total - paid);

/** The Clients list (clientRows' rows) and the sales it was made from, or { skip: reason }. */
export function toCoreClientAgeing(sales, rows, now) {
  const place = new Map((rows || []).map((c, n) => [c.id, n]));
  const word = (v) => String(v || '').toUpperCase();
  const bills = (sales || [])
    .filter((s) => place.has(s.shopId) && !s.voided_at && word(s.status) !== 'VOIDED' && !['PAID', 'VOIDED', 'FAILED'].includes(word(s.paymentStatus)))
    .map((s) => ({ date: s.date, who: place.get(s.shopId), unpaid: less(e4(s.totalAmount), e4(s.paidAmount)) }))
    .filter((b) => b.unpaid == null || b.unpaid > 0);
  const owed = (rows || []).map((c) => exactScaled(c.outstanding_balance || 0, 100));
  const bad = badRows(bills) || (owed.includes(null) ? 'amount' : null);
  if (bad) return { skip: bad };
  const { rows: given, pageRows, today } = rowsOf(bills, now, (d) => billDaysOld(d, now));
  return { input: { today, customers: owed.length, bills: given, owed }, pageRows };
}

/** Supplier ageing: the purchase and supplier rows as read, or { skip: reason }. */
export function toCoreSupplierAgeing(purchases, suppliers, now) {
  const shared = sharedNames(suppliers);
  const who = new Map(); const names = [];
  const bills = (purchases || [])
    .filter((p) => ['credit', 'on_credit', 'unpaid', 'due'].includes(String(p.payment_type || '').trim().toLowerCase()))
    .map((p) => ({ id: p.id, date: p.date, ...supplierLabel(p, supplierOf(p, suppliers, shared), shared), unpaid: less(e4(p.total_amount), e4(p.paid_amount)) }))
    // A bill with one paisa or less left on it is settled.
    .filter((b) => b.unpaid == null || b.unpaid >= 100);
  const bad = badRows(bills);
  if (bad) return { skip: bad };
  for (const b of bills) { if (!who.has(b.supplier_key)) { who.set(b.supplier_key, who.size); names.push(b.supplier_name); } b.who = who.get(b.supplier_key); }
  const { rows, pageRows, today } = rowsOf(bills, now, (d) => daysBetween(new Date(parseLocalDate(d).getTime() + TERMS * DAY), new Date(now)) + TERMS);
  const real = (list) => list.filter((b) => b[2] > 100);
  if (!rows.length) return { skip: 'no-bills' };
  return { input: { today, customers: who.size, bills: real(rows) }, pageRows, who: names, keys: [...who.keys()], ids: bills.map((b) => b.id) };
}

function outcome(web, rust, cls) {
  const fields = Object.keys(web).filter((k) => web[k] !== rust[k]).slice(0, 20);
  const only = (o) => Object.fromEntries(fields.map((k) => [k, o[k]]));
  return { status: 'different', fields, web: only(web), core: only(rust), cls };
}
const differ = (web, rust) => Object.keys(web).filter((k) => web[k] !== rust[k]);
function guarded(mapped, run) {
  if (mapped.skip) return { status: 'skipped', reason: mapped.skip };
  try { return run(); } catch (e) { if (e.reply) return { status: 'core-error', error: e.reply.error || null }; throw e; }
}

const BANDS = ['d0to30', 'd31to60', 'd60plus', 'd90plus'];

/** @param rows  the list's rows: `_overdue`, and the bands on `_facts.aging` */
export function compareClientAgeing(core, mapped, rows) {
  return guarded(mapped, () => {
    const web = Object.fromEntries(rows.flatMap((c, n) => {
      const a = c._facts?.aging;
      return [...BANDS.map((k) => [k, paise(a?.[k])]), ['bills', a?.unpaidBills || 0], ['oldest', a?.oldestDays || 0], ['overdue', paise(c._overdue)]]
        .map(([k, v]) => [`customer:${n}:${k}`, v]);
    }));
    // `parts` 1: the core's own figures. 100: every bill a hundred times over, so its bands come
    // back in 1/10,000 rupee, added up with nothing rounded, which is how the page adds them.
    const answer = (bills, parts = 1) => {
      const { customers } = ask(core, { ...mapped.input, bills: parts === 1 ? bills : bills.map((b) => b.with(2, b[2] * parts)) });
      const rust = Object.fromEntries(customers.flatMap((c, n) => {
        const over90 = c[4] + c[5] + c[6];
        return Object.entries({ d0to30: c[1], d31to60: c[2], d60plus: c[3] + over90, d90plus: over90, bills: c[7], oldest: c[8], overdue: c[9] })
          .map(([k, v]) => [`customer:${n}:${k}`, v]);
      }));
      // The overdue part is a division: on exactly half a paisa a binary number can fall a hair below.
      const half = (k) => {
        const [, n, what] = k.split(':'); const [total, notLate] = customers[n];
        // Rounded once, to the nearest paisa; exactly half can fall either way.
        if (parts > 1 && BANDS.includes(what)) return Math.abs(web[k] * parts - rust[k]) <= parts / 2;
        return what === 'overdue' && web[k] === rust[k] - 1 && (2n * BigInt(mapped.input.owed[n]) * BigInt(total - notLate)) % BigInt(2 * total) === BigInt(total);
      };
      const off = differ(web, rust);
      return { rust, off, half: off.every(half) };
    };
    const own = answer(mapped.input.bills);
    if (!own.off.length) return { status: 'same', fields: [] };
    if (own.half) return outcome(web, own.rust, 'ageing-half-paisa');
    if (answer(mapped.input.bills, 100).half) return outcome(web, own.rust, 'ageing-half-paisa-total');
    return outcome(web, own.rust, answer(mapped.pageRows).half || answer(mapped.pageRows, 100).half ? 'ageing-part-day' : 'unexplained');
  });
}

const DUE = ['CURRENT', '1-30', '31-60', '61-90', '91-120', '120+'];

/** @param aging  ageCreditBills' answer  @param table  the report's rows, one a supplier */
export function compareSupplierAgeing(core, mapped, aging, table) {
  return guarded(mapped, () => {
    const byKey = new Map(aging.rows.length ? table.map((t) => [t.supplier_key, t]) : []);
    const listed = new Map(aging.rows.map((r) => [r.id, r]));
    const bills = new Map(); const late = new Map();
    for (const r of aging.rows) { bills.set(r.supplier_key, (bills.get(r.supplier_key) || 0) + 1); late.set(r.supplier_key, Math.max(late.get(r.supplier_key) || 0, r.days_overdue)); }
    const web = Object.fromEntries([
      ...mapped.keys.flatMap((key, n) => [
        ...['total', ...DUE].map((k) => [`supplier:${n}:${k}`, paise(byKey.get(key)?.[k])]),
        [`supplier:${n}:bills`, bills.get(key) || 0], [`supplier:${n}:late`, late.get(key) || 0],
      ]),
      ['total', paise(aging.total)], ...DUE.map((k) => [k, paise(aging.bucketTotals[k])]),
    ]);
    const answer = (rows) => {
      const { customers, all } = ask(core, { ...mapped.input, bills: rows });
      return Object.fromEntries([
        ...customers.flatMap((c, n) => [...['total', ...DUE].map((k, i) => [`supplier:${n}:${k}`, c[i]]), [`supplier:${n}:bills`, c[7]], [`supplier:${n}:late`, Math.max(0, c[8] - TERMS)]]),
        ...['total', ...DUE].map((k, i) => [k, all[i]]),
      ]);
    };
    const rust = answer(mapped.input.bills);
    if (!differ(web, rust).length) return { status: 'same', fields: [] };
    // The page's ways put in, all three; the first one found gives the name.
    const why = new Set();
    const asPage = mapped.pageRows.flatMap((b, n) => {
      const row = listed.get(mapped.ids[n]);
      if (b[2] === 100) { if (!row) return []; why.add('ageing-one-paisa'); }
      const down = row && b[2] % 100 === 50 && b[2] - paise(row.amount) * 100 === 50;
      if (down) why.add('ageing-half-paisa');
      return [down ? b.with(2, b[2] - 50) : b];
    });
    const again = differ(web, answer(asPage)).length;
    return outcome(web, rust, again ? 'unexplained' : [...why][0] || 'ageing-part-day');
  });
}

function check(where, tenantId, map, compareWith, deps) {
  try {
    const storage = 'storage' in deps ? deps.storage : browserStorage();
    if (!coreUsable() || !shadowEnabled(tenantId, storage)) return Promise.resolve({ status: 'off' });
    const mapped = map(deps.now ?? Date.now()); // copied now
    return runShadow(where, storage, deps, mapped.input || mapped, (core) => compareWith(core, mapped)); // kept: numbers and days only
  } catch {
    return Promise.resolve({ status: 'failed' });
  }
}

/** Fire and forget: the Clients list has its rows. */
export function shadowClientAgeing(tenantId, sales, rows, deps = {}) {
  return check('client-ageing', tenantId, (now) => toCoreClientAgeing(sales, rows, now), (core, mapped) => compareClientAgeing(core, mapped, rows), deps);
}

/** Fire and forget: supplier ageing has its bills (`aging`) and its suppliers (`table`). */
export function shadowSupplierAgeing(tenantId, purchases, suppliers, aging, table, deps = {}) {
  return check('supplier-ageing', tenantId, (now) => toCoreSupplierAgeing(purchases, suppliers, now), (core, mapped) => compareSupplierAgeing(core, mapped, aging, table), deps);
}
