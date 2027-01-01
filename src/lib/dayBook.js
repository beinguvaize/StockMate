/**
 * What a sale actually put in the drawer on its own day.
 *
 * `sales.paidAmount` is a running total, not "taken on this date". When a
 * customer settles an old credit sale, settle_client_payment raises that sale's
 * paidAmount — and the DayBook was adding the money to the SALE's day. Two
 * things followed:
 *
 *  · a closed day's takings grew after the fact — 11 Jul gained ₹15,000 on
 *    1 Aug, and 17 Jun reported ₹13,860 of cash on a day whose real receipts
 *    were ₹0
 *  · the same money was counted twice — once on the sale's day here, again on
 *    the receipt's day through client_payments
 *
 * The settlement is already counted correctly, on its own date, from
 * client_payments. So a credit sale contributes to a day only when it has not
 * been written to since: that is what separates cash handed over at the counter
 * from a settlement that arrived later.
 *
 * Measured before choosing the rule: of 71 credit sales on the live tenant,
 * ZERO carry a paidAmount that was never touched again — so on today's data
 * this removes only wrongly-dated money and drops nothing genuine. The rule is
 * still a date comparison rather than "ignore credit sales", because a real
 * same-day part payment must keep counting.
 */

const num = (v) => Number(v || 0);
const day = (v) => String(v || '').slice(0, 10);

const paise = (v) => {
  const n = Number(v) || 0;
  return Math.sign(n) * Math.round(Math.abs(n) * 100);
};
/**
 * Add rupee amounts in whole paise. Added as they are, 0.3 - 0.1 - 0.2 lands a
 * hair below 0, and a day that ends on 0 becomes a deficit.
 */
export const addUp = (...rupees) => rupees.reduce((t, v) => t + paise(v), 0) / 100;

/**
 * A voided bill. void_sale leaves the row (deleted_at empty) with its
 * statuses VOIDED, so a read that filters only deleted_at still returns it.
 * voided_at decides too: a late write can put paymentStatus back to PENDING.
 */
export function isVoidedBill(s = {}) {
  return Boolean(s.voided_at)
    || [s.paymentStatus, s.status].some((v) => String(v || '').toUpperCase() === 'VOIDED');
}

/** The same as a filter for the server. */
export const VOIDED_BILL_FILTER = 'voided_at.not.is.null,status.eq.VOIDED,paymentStatus.eq.VOIDED';

/** True when the sale was written to on a later day than it was made. */
export function settledLater(s = {}) {
  const d = day(s.date);
  const u = day(s.updated_at);
  return Boolean(d && u && u > d);
}

/**
 * Money received for this sale ON ITS OWN DATE.
 *
 * Non-credit sales with no recorded paidAmount are treated as fully received —
 * they predate paidAmount being tracked, and a cash sale with no figure means
 * the cash was taken.
 */
export function receivedOnDay(s = {}) {
  const total = num(s.totalAmount);
  const method = String(s.paymentMethod || '').toUpperCase();

  // A credit sale settled afterwards contributes nothing to its own day.
  if (method === 'CREDIT' && settledLater(s)) return 0;

  const status = String(s.paymentStatus ?? s.status ?? '').toUpperCase();
  if (status === 'PAID' || status === 'COMPLETED') return total;

  const rawPaid = s.paidAmount ?? s.paid_amount;
  if (rawPaid == null && method !== 'CREDIT') return total;

  return Math.min(num(rawPaid), total);
}

/** The part of a sale still owed at the end of its own day. */
export function receivableOnDay(s = {}) {
  return Math.max(0, addUp(s.totalAmount, -receivedOnDay(s)));
}

/**
 * The cash a day starts with, when nobody opened it.
 *
 * `openingBal` was `Number(record?.opening_balance) || 0`, so a day with no
 * day_book row began at ZERO. Opening a day is a manual act, and on the live
 * tenant only 2 of the 14 days in August had a row at all — while twelve of
 * them moved cash, including ₹30,000 to suppliers on the 5th and ₹35,685 on the
 * 10th. Every one of those days showed a cash position starting from nothing.
 *
 * The previous closing was already known to the page and merely OFFERED as a
 * suggestion to accept by hand, which is the same manual act again.
 *
 * So: carry forward from the last day that was actually CLOSED and counted, then
 * replay the net cash movement of every day since. Not "yesterday's closing" —
 * on this data most days have no row, and an open day stores a closing of 0
 * until it is closed, so inheriting that would carry a zero forward.
 *
 * Returns `null` when no closed day exists at all; the caller keeps the old
 * behaviour rather than inventing a position out of nothing.
 */
/**
 * The day a carried opening starts from: the most recent CLOSED day strictly
 * before `selectedDate`. A counted day is the only thing worth trusting as a
 * starting point. Pass the rows of ONE drawer (store); null when none.
 */
export function carryAnchor(selectedDate, dayBookRows = []) {
  const target = day(selectedDate);
  if (!target) return null;
  return (dayBookRows || [])
    .filter(r => r && r.is_closed && day(r.date) && day(r.date) < target)
    .sort((a, b) => (day(a.date) < day(b.date) ? 1 : -1))[0] || null;
}

export function carriedOpening(selectedDate, dayBookRows = [], netByDay = {}) {
  const target = day(selectedDate);
  if (!target) return null;

  const anchor = carryAnchor(target, dayBookRows);
  if (!anchor) return null;

  const from = day(anchor.date);
  // What was actually counted that night, falling back to the computed close.
  const start = anchor.physical_cash != null
    ? addUp(anchor.physical_cash)
    : addUp(anchor.closing_balance);

  // Replay every day AFTER the anchor and BEFORE the target.
  let bal = start;
  Object.keys(netByDay || {})
    .filter(d => d > from && d < target)
    .sort()
    .forEach(d => { bal = addUp(bal, netByDay[d]); });

  return { opening: bal, from, counted: anchor.physical_cash != null, moved: bal !== start };
}

/**
 * Which payment methods land in a bank-type account rather than the drawer.
 *
 * Lived in DayBook.jsx while saleReceiptsByMode needed the same rule; two
 * copies of "what counts as bank" is how a card sale ends up in neither total.
 * CREDIT is deliberately absent: it is settled later, not received now.
 */
export const BANK_METHODS = ['BANK', 'UPI', 'TRANSFER', 'NEFT', 'RTGS', 'CARD', 'CHEQUE'];
export const isBankMethod = (m) => BANK_METHODS.includes(String(m || '').toUpperCase());

/**
 * Sale money that reached the drawer on a given day, split by where it landed.
 *
 * Read from the ledger, not from the sales rows, because a sale is dated when
 * the BILL was raised. A ₹1,185 collection made on 31 Aug against a 10 Aug bill
 * is not in the 31st's sales at all, while the 10th counts the whole
 * paidAmount — later collections included. That is how a closed day grew after
 * it was signed off. The ledger carries one row per payment event with its own
 * date, so it is the only source that answers "what came in today".
 *
 * Pass only ref_type='SALE' rows. Client payments reach the drawer through
 * their own table; counting them here as well would double them.
 *
 * @param {Array} rows account_transactions rows for the day
 * @returns {{cash:number, bank:number, total:number}}
 */
export function saleReceiptsByMode(rows = []) {
  let cash = 0;
  let bank = 0;
  let cashReversed = 0;
  let bankReversed = 0;
  for (const r of rows || []) {
    if (!r) continue;
    const mode = String(r.mode || 'CASH').toUpperCase();
    // A later collection taken back (reverse_sale_collection, 20270230) is
    // money OUT of the drawer on the day it was reversed, its own line. Netting
    // it into the day's sales showed "Cash Sales -600" and no log line.
    if (isCollectionReversal(r)) {
      if (mode === 'CASH') cashReversed = addUp(cashReversed, r.amount);
      else if (isBankMethod(mode)) bankReversed = addUp(bankReversed, r.amount);
      continue;
    }
    // Any other OUT on a sale is a correction; it reduces the day's takings
    // rather than being ignored.
    const signed = String(r.direction || 'IN').toUpperCase() === 'OUT'
      ? -num(r.amount)
      : num(r.amount);
    if (mode === 'CASH') cash = addUp(cash, signed);
    else if (isBankMethod(mode)) bank = addUp(bank, signed);
    // Anything else (an unrecognised mode) is deliberately left out of both
    // rather than guessed into one — a drawer count must not inherit a guess.
  }
  return { cash, bank, total: addUp(cash, bank), cashReversed, bankReversed };
}

/**
 * What a purchase's cash-book row (ref_type PURCHASE) says was paid at the
 * counter: OUT is paid, an IN gives it back. On a credit purchase it is the
 * part paid now. Money paid to the supplier later is not in it: that is a
 * supplier payment, with its own row.
 */
export const purchaseRowPaid = (r = {}) => (String(r.direction || 'OUT').toUpperCase() === 'IN' ? -num(r.amount) : num(r.amount));

/**
 * A reversing row written by reverse_sale_collection (20270230): an OUT on a
 * sale with the note 'Collection reversed'. Read by the note, not by the
 * reverses_id column, so this works before the column exists on a server.
 */
export function isCollectionReversal(r) {
  return !!r && String(r.direction || '').toUpperCase() === 'OUT'
    && String(r.note || '').trim() === 'Collection reversed';
}

/** Cash-book rows of the drawer that no other list of the Day Book holds. */
export const OTHER_CASH_KINDS = ['TRANSFER', 'LOAN_EMI', 'MANUAL', 'STAFF_ADVANCE'];

/** The drawer's account, the one save_day_book posts to; null in a shop with no cash account. */
export function cashAccountId(accounts = []) {
  const [first] = (accounts || [])
    .filter((a) => a && !a.deleted_at && String(a.type || '').toUpperCase() === 'CASH')
    .sort((a, b) => Number(!!b.is_default) - Number(!!a.is_default)
      || (Date.parse(a.created_at) || 0) - (Date.parse(b.created_at) || 0));
  return first ? first.id : null;
}

/**
 * The rows that moved the drawer outside the Day Book's own lists: transfers,
 * loan payments, entries by hand, staff advances. The account says it, not the
 * mode: a transfer and an entry by hand have none, and a loan payment says BANK
 * whatever account it was paid from. Only a staff advance says how it was paid.
 * A row with no cash account to match, or of any other kind, is left out: sales,
 * payments, purchases, expenses and refunds have their own list, and the
 * difference of a day close (DAY_CLOSE_VARIANCE) is in the count already.
 */
export function otherCashRows(rows = [], accounts = []) {
  const drawer = cashAccountId(accounts);
  if (!drawer) return [];
  const names = new Map((accounts || []).map((a) => [a.id, a.name]));
  return (rows || [])
    .filter((r) => r && r.account_id === drawer && OTHER_CASH_KINDS.includes(r.ref_type)
      && !(r.ref_type === 'STAFF_ADVANCE' && isBankMethod(r.mode)))
    .map((r) => ({ ...r, other_account: names.get(r.counter_account_id) || null }));
}

export const isCashIn = (r = {}) => String(r.direction || '').toUpperCase() === 'IN';

/** What an "other cash" row is called: [title, note]. The phone says the same (day_book_rules.dart). */
export function otherCashName(r = {}) {
  const into = isCashIn(r);
  const note = String(r.note || '').trim();
  if (r.ref_type === 'TRANSFER') {
    const own = note === 'Transfer in' || note === 'Transfer out' ? '' : note;
    return [r.other_account ? `Transfer ${into ? 'from' : 'to'} ${r.other_account}` : `Transfer ${into ? 'in' : 'out'}`, own];
  }
  if (r.ref_type === 'LOAN_EMI') return [note || 'Loan payment', ''];
  if (r.ref_type === 'STAFF_ADVANCE') return [note || (into ? 'Staff advance paid back' : 'Staff advance'), ''];
  return note ? [note, 'Entry by hand'] : ['Entry by hand', ''];
}

/**
 * The interest of a loan payment (pay_loan_emi), booked as an expense. It is
 * inside the payment, whose cash-book row holds the full amount, so it is no
 * money out of its own. An older payment's interest says BANK or CASH: that one
 * has a cash-book row and did leave an account, as any expense.
 */
export const isLoanInterest = (e = {}) => String(e.payment_method || '').toUpperCase() === 'LOAN_EMI';
