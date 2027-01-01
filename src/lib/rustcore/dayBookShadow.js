/**
 * The Rust core as a silent second opinion on a day of the Day Book
 * (lib/dayBookView buildDayLedger, lib/dayBook): the opening it was given or
 * carries over, cash and bank in and out by kind, what is still owed on the
 * day's bills, the closing, and the balance the log ends on, against the same
 * rule on whole paise (desktop-rs/core/src/day_book.rs).
 *
 * Which rows the page has read, and which belong to the chosen store, is taken
 * as given: the store rule is the page's (a row with no store is All Stores').
 *
 * Same promises and the same switch as shadow.js: the demo shop and the browser
 * flag only, fire and forget, never throws, shows nothing, changes nothing,
 * calls no server.
 */
import { shadowEnabled, runShadow, coreUsable, exactScaled } from './shadow';
import { browserStorage } from './flag';
import { ALL_STORES } from '../dayBookView';
import { addUp, isBankMethod, isCollectionReversal, isCashIn, isLoanInterest, isVoidedBill, purchaseRowPaid, settledLater } from '../dayBook';

const MOST = 20000; // rows the core takes
const paise = (n) => Math.round((Number(n) || 0) * 100) || 0;
const money = (v) => exactScaled(v || 0, 100);
// A figure Close Day saved before the page added in paise can hold binary noise (0.30000000000000004).
const saved = (v) => money(paise(v) / 100);
const flag = Number;
const upper = (v) => String(v || '').toUpperCase();
const dayOf = (d) => { const m = /^(\d{4})-(\d\d)-(\d\d)/.exec(String(d ?? '')); return m ? Number(m[1] + m[2] + m[3]) : null; };
const mode = (m) => (!m ? 2 : upper(m) === 'CASH' ? 0 : isBankMethod(m) ? 1 : 3);
const isOut = (r, unsaid) => upper(r.direction || unsaid) === 'OUT';

/** What the page was given (buildDayLedger's argument), as the core's JSON, or { skip: reason }. */
export function toCoreDay({ selectedDate, storeFilter = ALL_STORES, record, dayBook, gap, ...read }) {
  const day = dayOf(selectedDate);
  const store = (r) => r.location_id || ALL_STORES;
  const here = (r) => storeFilter === ALL_STORES || store(r) === storeFilter;
  const all = (list) => [...(read[list] || []), ...(gap?.[list] || [])].filter(Boolean);
  const row = (kind, how, amount = 'amount') => (r) => [dayOf(r.date), kind(r), mode(r[how]), money(r[amount])];
  const saleMoney = (r) => (isCollectionReversal(r) ? 2 : flag(isOut(r, 'IN')));
  const lists = [
    [[day, flag(!!record?.id), record?.id ? saved(record.opening_balance) : 0]],
    (dayBook || []).filter((b) => store(b) === storeFilter)
      .map((b) => [dayOf(b.date), flag(!!b.is_closed), flag(b.physical_cash != null), saved(b.physical_cash), saved(b.closing_balance)]),
    (read.sales || []).filter((s) => here(s) && dayOf(s.date) === day).map((s) => [
      money(s.totalAmount), money(s.paidAmount), flag(s.paidAmount != null),
      flag(['PAID', 'COMPLETED'].includes(upper(s.paymentStatus))), flag(upper(s.paymentMethod) === 'CREDIT'),
      flag(settledLater(s)), flag(!isVoidedBill(s)),
    ]),
    [
      ...all('saleReceipts').filter(here).map(row(saleMoney, 'mode')),
      ...all('clientPayments').map(row(() => 3, 'payment_method')),
      ...all('expenses').filter((e) => here(e) && !isLoanInterest(e)).map(row(() => 4, 'payment_method')),
      ...all('purchaseMoney').map((r) => ({ ...r, amount: purchaseRowPaid(r) })).map(row(() => 5, 'mode')),
      ...all('supplierPayments').map(row(() => 6, 'payment_method')),
      ...all('clientRefunds').filter((r) => isOut(r, 'OUT')).map(row(() => 7, 'mode')),
      // The core has no kind for other cash: in goes with the collections, out
      // with the expenses, and compareDay adds the page's own there too.
      ...all('otherCash').map((r) => ({ ...r, mode: 'CASH' })).map(row((r) => (isCashIn(r) ? 3 : 4), 'mode')),
    ],
  ];
  if ([lists[0], lists[1], lists[3]].some((rows) => rows.some((r) => r[0] == null))) return { skip: 'date' };
  if (lists.some((rows) => rows.some((r) => r.includes(null)))) return { skip: 'amount' };
  if (lists.some((rows) => rows.length > MOST)) return { skip: 'too-many-rows' };
  return { input: { lists } };
}

const TOTALS = ['openingBal', 'closingBal', 'cashIn', 'bankIn', 'cashOut', 'bankOut', 'creditSales'];
// The page's figure for [cash, bank] of a kind; a sale's money is less its corrections.
const PAIRS = [
  ['cashSales', 'bankSales', 0], ['cashReversed', 'bankReversed', 2], ['cashCollect', 'bankCollect', 3], ['cashExpenses', 'bankExpenses', 4],
  ['cashPurchPaid', 'bankPurchPaid', 5], ['cashSupPay', 'bankSupPay', 6], ['cashRefunds', 'bankRefunds', 7],
];

/** @param ledger  buildDayLedger's answer */
export function compareDay(core, mapped, ledger) {
  if (mapped.skip) return { status: 'skipped', reason: mapped.skip };
  const reply = JSON.parse(core.day_book(JSON.stringify(mapped.input)));
  if (reply?.ok !== true) return { status: 'core-error', error: reply?.error || null };
  const [day, ...kinds] = reply.lines.map((l) => l.map(Number));
  const rust = Object.fromEntries([
    ...TOTALS.map((k, n) => [k, day[n]]),
    ...PAIRS.flatMap(([cash, bank, kind]) => [cash, bank].map((k, at) => [k, kinds[kind][at] - (kind ? 0 : kinds[1][at])])),
    ['logEnds', day[1]],
  ]);
  rust.deficit = flag(day[1] < 0);
  const entries = ledger.entries || [];
  const last = entries.length ? entries[entries.length - 1].runningBalance : ledger.openingBal;
  const web = Object.fromEntries(Object.keys(rust).map((k) => [k, paise(k === 'logEnds' ? last : ledger[k])]));
  web.cashCollect += paise(ledger.otherCashIn);
  web.cashExpenses += paise(ledger.otherCashOut);
  // Late cash is the server's figure, which the core does not know: left out of both.
  const late = ledger.lateCash || 0;
  web.closingBal -= paise(late);
  web.logEnds -= paise(late);
  web.deficit = flag((late ? addUp(ledger.closingBal, -late) : ledger.closingBal) < 0); // as the page words its closing tile
  const fields = Object.keys(web).filter((k) => web[k] !== rust[k]);
  if (!fields.length) return { status: 'same', fields };
  const only = (o) => Object.fromEntries(fields.map((k) => [k, o[k]]));
  const cls = fields.join() === 'deficit' && rust.closingBal === 0 ? 'day-deficit-of-nothing' : 'unexplained';
  return { status: 'different', fields, web: only(web), core: only(rust), cls };
}

/** Fire and forget: the Day Book has read a day (`given`) and has its figures (`ledger`). */
export function shadowDayBook(tenantId, given, ledger, deps = {}) {
  try {
    const storage = 'storage' in deps ? deps.storage : browserStorage();
    if (!coreUsable() || !shadowEnabled(tenantId, storage)) return Promise.resolve({ status: 'off' });
    const mapped = toCoreDay(given); // copied now
    return runShadow('day-book', storage, deps, mapped.input || mapped, (core) => compareDay(core, mapped, ledger)); // kept: numbers and days only
  } catch {
    return Promise.resolve({ status: 'failed' });
  }
}
