/**
 * Day Book view logic (web redesign, approved mockups daybook-01 to 12).
 *
 * buildDayLedger is the page's ledger computation, moved out of DayBook.jsx
 * so it can be tested without opening the page. What counts as cash lives in
 * ONE place, dayCashFlow, used for the day itself and for every day a carried
 * opening replays.
 * The rest are display helpers: labels, tones, the history table's rows.
 */
import { addUp, receivedOnDay, receivableOnDay, carriedOpening, carryAnchor, isBankMethod, saleReceiptsByMode, isCollectionReversal, isVoidedBill, purchaseRowPaid, isCashIn, otherCashName, isLoanInterest } from './dayBook';
import { formatDate, formatTime, formatShortDateTime } from './utils';

export const ALL_STORES = '00000000-0000-0000-0000-000000000000';

/** The client a bill belongs to, if any ('WALKIN' and blanks are no client). */
const billClientId = (s) => {
  const id = s?.shopId ?? s?.clientId ?? s?.customerInfo?.id ?? null;
  return id && String(id).toUpperCase() !== 'WALKIN' ? String(id) : null;
};
/**
 * Money taken at the counter on a CREDIT bill of NO client. A client's counter
 * money is a client payment (process_sale books 'CP-' + bill id), so it is in
 * the collections already, whichever bill the receipt later settled. A bill of
 * no client has no such payment and, on the server, no cash-book row either:
 * it is shown but never counted in cash in or the closing.
 */
const isWalkInCreditCounter = (s, recv) => (s.paymentMethod || '').toUpperCase() === 'CREDIT'
  && !billClientId(s) && recv(s) > 0;

const isCashM = (m) => (m || 'CASH').toUpperCase() === 'CASH';

const dayOf = (v) => String(v || '').slice(0, 10);
const sum = (rows, f) => addUp(...rows.map(f));
const amt = (r) => Number(r.amount) || 0;

/**
 * THE Day Book cash rule: what one day's rows put into and took out of the
 * drawer. The selected day's tiles and the carried opening (every day
 * between the last count and this one) both come from here, so the two can
 * never disagree about what moved cash.
 *
 *  · in  = sale receipts taken in CASH (ledger rows, by the day received)
 *        + cash client collections
 *        (money taken at the counter on a CREDIT bill: a client's is a client
 *        payment, already in the collections; a bill of no client has no
 *        cash-book row, so it is shown but not counted here)
 *        + other cash in (otherCashRows: a transfer in, an entry by hand, a
 *          staff advance paid back)
 *  · out = cash expenses + cash supplier payments
 *        + cash paid for purchases at the counter (PURCHASE ledger rows): a
 *          purchase says only its total, and one on credit with a part paid
 *          now took that part out of the drawer
 *        + cash paid back to customers (refunds: CLIENT_REFUND ledger rows)
 *        + cash collections taken back off a bill (20270230 reversals; kept
 *          out of cash sales so the sales line never goes negative)
 *        + other cash out (a transfer out, a loan payment in full, an entry by
 *          hand, a staff advance). The interest expense of a loan payment is
 *          inside that payment and is not taken out a second time.
 *
 * Bank/UPI and credit are reported beside it, never inside it. Pass rows
 * for one day; `storeFilter` narrows the rows that carry a store.
 */
export function dayCashFlow({
  sales, expenses, clientPayments, purchaseMoney, supplierPayments, saleReceipts, clientRefunds = [], otherCash = [],
  storeFilter = ALL_STORES,
}) {
  const storeMatch = (s) => storeFilter === ALL_STORES || (s.location_id || ALL_STORES) === storeFilter;
  const daySales     = (sales || []).filter(storeMatch);
  const dayExpenses  = (expenses || []).filter(storeMatch);
  const dayCollect   = clientPayments || [];
  // Like the supplier payments, business-wide.
  const paidRows     = purchaseMoney || [];
  // Supplier repayments: no location_id on the table, so business-wide.
  const daySupPays   = supplierPayments || [];
  const recv = receivedOnDay;

  // ── Receipts ──────────────────────────────────────────────────────────────
  // Sale receipts come from the ledger (account_transactions), by the day the
  // money arrived — see saleReceiptsByMode.
  const receipts    = saleReceiptsByMode((saleReceipts || []).filter(storeMatch));
  const cashSales   = receipts.cash;
  const bankSales   = receipts.bank;
  // A voided bill is owed by nobody and was not a sale.
  const liveSales   = daySales.filter(s => !isVoidedBill(s));
  const creditSales = sum(liveSales, receivableOnDay);
  // Money taken at the counter on a CREDIT bill of NO client: reported, but
  // not cash in (the server posts no cash-book row for it). A client's
  // counter money is a client payment, already in the collections.
  const creditPaid  = sum(liveSales.filter(s => isWalkInCreditCounter(s, recv)), recv);
  const cashCollect = sum(dayCollect.filter(p => (p.payment_method || '').toUpperCase() === 'CASH'), amt);
  const bankCollect = sum(dayCollect.filter(p => isBankMethod(p.payment_method)), amt);
  // Business-wide too: these rows carry no store.
  const otherCashIn   = sum((otherCash || []).filter(isCashIn), amt);
  const cashIn        = addUp(cashSales, cashCollect, otherCashIn);
  const bankIn        = addUp(bankSales, bankCollect);
  const totalReceipts = addUp(cashIn, bankIn);

  // ── Payments ──────────────────────────────────────────────────────────────
  const totalExpenses  = sum(dayExpenses, amt);
  const saidCash       = dayExpenses.filter(e => isCashM(e.payment_method));
  const cashExpenses   = sum(saidCash, amt);
  const bankExpenses   = addUp(totalExpenses, -cashExpenses, -sum(dayExpenses.filter(isLoanInterest), amt));
  const cashPurchPaid  = sum(paidRows.filter(r => isCashM(r.mode)), purchaseRowPaid);
  const bankPurchPaid  = sum(paidRows.filter(r => isBankMethod(r.mode)), purchaseRowPaid);
  const cashSupPay     = sum(daySupPays.filter(p => isCashM(p.payment_method)), amt);
  const bankSupPay     = sum(daySupPays.filter(p => !isCashM(p.payment_method)), amt);
  const totalPurchPaid = addUp(cashPurchPaid, bankPurchPaid, cashSupPay, bankSupPay);
  // Money paid back (refunds), from the cash book: OUT rows, by mode.
  const refundRows     = (clientRefunds || []).filter(r => r && String(r.direction || 'OUT').toUpperCase() === 'OUT');
  const cashRefunds    = sum(refundRows.filter(r => isCashM(r.mode)), amt);
  const bankRefunds    = sum(refundRows.filter(r => !isCashM(r.mode)), amt);
  const totalRefunds   = addUp(cashRefunds, bankRefunds);
  // Later collections taken back off a bill (20270230): money out, by mode.
  const cashReversed   = receipts.cashReversed;
  const bankReversed   = receipts.bankReversed;
  const totalReversed  = addUp(cashReversed, bankReversed);
  const otherCashOut   = sum((otherCash || []).filter(r => !isCashIn(r)), amt);
  const cashOut        = addUp(cashExpenses, cashPurchPaid, cashSupPay, cashRefunds, cashReversed, otherCashOut);
  const bankOut        = addUp(bankPurchPaid, bankSupPay, bankExpenses, bankRefunds, bankReversed);
  const totalPayments  = addUp(cashOut, bankOut);

  return {
    cashSales, bankSales, creditSales, creditPaid,
    cashCollect, bankCollect,
    cashIn, bankIn, totalReceipts,
    totalExpenses, cashExpenses, bankExpenses,
    cashPurchPaid, bankPurchPaid, cashSupPay, bankSupPay, totalPurchPaid,
    cashRefunds, bankRefunds, totalRefunds,
    cashReversed, bankReversed, totalReversed,
    otherCashIn, otherCashOut,
    cashOut, bankOut, totalPayments,
    net: addUp(cashIn, -cashOut),
  };
}

/**
 * The cash a day opens with when nobody saved one: the last counted close
 * (for this drawer) plus dayCashFlow's net for EVERY day after it and
 * before `selectedDate` — days with no day_book row included. `rows` holds
 * the money rows for those in-between days (any dates; out-of-range ones are
 * ignored). Null when the drawer has never been closed.
 */
export function carriedOpeningFor({
  selectedDate, dayBook, storeFilter = ALL_STORES,
  sales, expenses, clientPayments, purchaseMoney, supplierPayments, saleReceipts, clientRefunds, otherCash,
}) {
  const drawer = (dayBook || []).filter(r => (r.location_id || ALL_STORES) === (storeFilter || ALL_STORES));
  const anchor = carryAnchor(selectedDate, drawer);
  if (!anchor) return null;
  const from = dayOf(anchor.date);
  const target = dayOf(selectedDate);
  const inGap = (r) => { const d = dayOf(r && r.date); return d > from && d < target; };
  const groups = {};
  const put = (key, list) => (list || []).filter(inGap).forEach(r => {
    const d = dayOf(r.date);
    (groups[d] ||= { sales: [], expenses: [], clientPayments: [], purchaseMoney: [], supplierPayments: [], saleReceipts: [], clientRefunds: [], otherCash: [] })[key].push(r);
  });
  put('sales', sales); put('expenses', expenses); put('clientPayments', clientPayments);
  put('purchaseMoney', purchaseMoney); put('supplierPayments', supplierPayments); put('saleReceipts', saleReceipts);
  put('clientRefunds', clientRefunds); put('otherCash', otherCash);
  const netByDay = {};
  for (const [d, g] of Object.entries(groups)) netByDay[d] = dayCashFlow({ ...g, storeFilter }).net;
  return carriedOpening(selectedDate, [anchor], netByDay);
}

/**
 * The log lines of a day's purchases, what was paid read from the cash book.
 * A credit purchase keeps its line (moves nothing) and has a second one for
 * the part paid now. One with no cash-book row shows its total, marked, and
 * moves nothing; a row no purchase of the day explains has its own line. So
 * the lines add up to what dayCashFlow takes out of the drawer.
 */
function purchaseLines(purchases, money, selectedDate) {
  const line = (row, amount, method, moves, more = {}) => ({
    id: row.id, type: 'EXPENSE', category: 'Purchase', title: 'Purchase Payment', note: 'Supplier payment',
    method: method || 'CASH', amount, cash: moves && isCashM(method) ? -amount : 0,
    createdAt: row.created_at || row.date || selectedDate, ...more,
  });
  const ids = new Set(purchases.map(p => String(p.id)));
  return [
    ...purchases.flatMap(p => {
      const total = Number(p.total_amount) || 0;
      const rows = money.filter(r => String(r.ref_id ?? '') === String(p.id));
      const paid = sum(rows, purchaseRowPaid);
      if (String(p.payment_type || '').toUpperCase() === 'CREDIT') {
        return [line(p, total, p.payment_type, false),
          ...(Math.abs(paid) >= 0.005
            ? [line(p, paid, rows[0].mode, true, { id: `${p.id}-paid`, title: 'Paid on credit purchase' })] : [])];
      }
      if (!rows.length) return [line(p, total, p.payment_type, false, { note: 'not in the cash book' })];
      return [line(p, paid, rows[0].mode, true, addUp(total, -paid) >= 0.01 ? { note: `Paid ${paid} of ${total}` } : {})];
    }),
    ...money.filter(r => !ids.has(String(r.ref_id ?? ''))).map(r =>
      line(r, purchaseRowPaid(r), r.mode, true, { note: r.note || 'Supplier payment' })),
  ];
}

/**
 * The selected day's ledger. `record` is the day_book row the page looked up
 * with getDayBookForDate; `purchaseMoney` holds the PURCHASE rows of the cash
 * book (what was paid; `purchases` only names the lines); `otherCash` holds
 * otherCashRows; `gap` holds the
 * money rows of the days between the last count and this day, for the
 * carried opening. `late` is the server's late cash for this day (20270316):
 * what reached the cash book for days already closed. It is no part of any
 * opening, saved or carried, so it is added beside it; null when the server
 * has none to tell.
 */
export function buildDayLedger({
  sales, expenses, clientPayments, purchases, purchaseMoney, supplierPayments, saleReceipts, clientRefunds = [], otherCash = [], dayBook,
  selectedDate, storeFilter = ALL_STORES, record, gap = {}, voidedBillIds = [], noCarry = false, late = null,
}) {
  const storeMatch = (s) => storeFilter === ALL_STORES || (s.location_id || ALL_STORES) === storeFilter;
  const onDay = (r) => r && dayOf(r.date) === selectedDate;
  const daySales      = (sales      || []).filter(s => onDay(s) && storeMatch(s));
  const dayExpenses   = (expenses   || []).filter(e => onDay(e) && storeMatch(e));
  const dayCollect    = (clientPayments || []).filter(onDay);
  const dayPurchases  = (purchases  || []).filter(onDay);
  const dayPurchMoney = (purchaseMoney || []).filter(onDay);
  const daySupPays    = (supplierPayments || []).filter(onDay);
  const dayRefunds    = (clientRefunds || []).filter(onDay);
  const dayOther      = (otherCash || []).filter(onDay);
  const recv = receivedOnDay;
  const isCash = isCashM;

  const flow = dayCashFlow({
    sales: daySales, expenses: dayExpenses, clientPayments: dayCollect, purchaseMoney: dayPurchMoney,
    supplierPayments: daySupPays, saleReceipts: (saleReceipts || []).filter(onDay), clientRefunds: dayRefunds, otherCash: dayOther, storeFilter,
  });
  const {
    cashSales, bankSales, creditSales, cashCollect, bankCollect, cashIn, bankIn, totalReceipts,
    totalExpenses, cashExpenses, bankExpenses, cashPurchPaid, bankPurchPaid, cashSupPay, bankSupPay,
    totalPurchPaid, cashOut, bankOut, totalPayments, cashRefunds, bankRefunds, totalRefunds,
    cashReversed, bankReversed, totalReversed, otherCashIn, otherCashOut,
  } = flow;
  // The day's cash-book sale rows (store filter as the totals). Every one of
  // them is on exactly one log line, with the same sign and mode the totals
  // read, so the running balance ends at the closing on every day.
  const dayLedger = (saleReceipts || []).filter(r => onDay(r) && storeMatch(r));
  const dayReversals = dayLedger.filter(isCollectionReversal);
  // A later collection (settle_sale_payment): its own line, its own mode.
  const isLater = (r) => String(r.direction || 'IN').toUpperCase() !== 'OUT'
    && String(r.note || '').startsWith('Collection');
  const signed = (r) => (String(r.direction || 'IN').toUpperCase() === 'OUT' ? -amt(r) : amt(r));
  const isCashRow = (r) => String(r.mode || 'CASH').toUpperCase() === 'CASH';
  const todaysSaleIds = new Set(daySales.map(s => String(s.id)));
  // What each of today's bills took at the till today (all modes, and cash
  // only), from the cash book.
  const tillBySale = new Map();
  const tillCashBySale = new Map();
  const isTill = (r) => !isCollectionReversal(r) && !isLater(r) && todaysSaleIds.has(String(r.ref_id ?? ''));
  for (const r of dayLedger) {
    if (!isTill(r)) continue;
    const id = String(r.ref_id);
    tillBySale.set(id, addUp(tillBySale.get(id), signed(r)));
    tillCashBySale.set(id, addUp(tillCashBySale.get(id), isCashRow(r) ? signed(r) : 0));
  }
  const carried     = record?.id || noCarry ? null : carriedOpeningFor({
    selectedDate, dayBook, storeFilter, ...gap,
  });
  const openingBal  = record?.id
    ? addUp(record.opening_balance)   // a day saved before the sums were in paise can hold a hair
    : (carried ? carried.opening : 0);
  const lateCash    = noCarry ? 0 : addUp(late);
  const closingBal  = addUp(openingBal, lateCash, cashIn, -cashOut);
  const isLocked          = !!record?.is_closed;
  const closedAt          = record?.closed_at || null;
  const hasOpening        = !!record?.id;
  const savedPhysicalCash = record?.physical_cash != null ? Number(record.physical_cash) : null;
  const savedVariance     = record?.variance      != null ? Number(record.variance)      : null;

  // ── Transaction log ───────────────────────────────────────────────────────
  // Each line carries `cash`: what it put into (+) or took out of (−) the
  // drawer, by the same rule as dayCashFlow. The running balance adds these.
  const cashIfM = (m, v) => (isCash(m) ? v : 0);
  // The day's bills as listed (here, and in Bank Reconciliation's match
  // list): a voided bill only while the cash book still holds money for it.
  // That money is in the totals, so the bill stays.
  const shownSales = daySales.filter(s => !isVoidedBill(s) || tillBySale.has(String(s.id)));
  // Lines of a voided bill are marked, so the owner sees why cash moved for a
  // bill that is no longer in sales. `voidedBillIds` names the voided bills
  // of other days that today's cash rows belong to: it marks lines, no more.
  const voidedIds = new Set([...daySales.filter(isVoidedBill).map(s => String(s.id)), ...voidedBillIds.map(String)]);
  const voidedMark = (billId) => (voidedIds.has(String(billId ?? '')) ? { voided: true } : {});
  const otherLine = (r) => {
    const [title, note] = otherCashName(r);
    return {
      id: r.id, type: isCashIn(r) ? 'INCOME' : 'EXPENSE', category: 'Other cash', title, note, method: 'CASH', other: true,
      amount: amt(r), cash: isCashIn(r) ? amt(r) : -amt(r), createdAt: r.created_at || r.date || selectedDate,
    };
  };
  const entries = [
    ...shownSales.map(s => {
      const tot = Number(s.totalAmount) || 0;
      const isCredit = (s.paymentMethod || '').toUpperCase() === 'CREDIT';
      const inBook = tillBySale.has(String(s.id));
      // Takings at the till today (cash book), so the log adds each rupee
      // once next to its collection and reversal lines. A bill with no
      // cash-book row (an old bill, or not uploaded yet) shows its own figure
      // but moves nothing: the totals read the cash book.
      const got = !isCredit && inBook ? tillBySale.get(String(s.id)) : recv(s);
      const due = Math.max(0, addUp(tot, -got));
      const items = s.items?.map(i => i.name || i.productName).filter(Boolean).slice(0, 3).join(', ') || '';
      const noBook = !isCredit && !inBook && got > 0;
      return {
        id:        s.id,
        ...voidedMark(s.id),
        type:      isCredit ? 'CREDIT_SALE' : 'INCOME',
        category:  'Sale',
        title:     s.customerInfo?.name ? `Sale — ${s.customerInfo.name}` : 'Sale (Walk-in)',
        // Nobody owes the rest of a voided bill: what was paid, and no due.
        note:      [due > 0 ? `${items}${items ? ' · ' : ''}Paid ${got} of ${tot}${isVoidedBill(s) ? '' : ` · due ${due}`}` : items,
                    noBook ? 'not in the cash book' : ''].filter(Boolean).join(' · '),
        method:    s.paymentMethod || 'CASH',
        amount:    got,
        invoiceAmount: tot,
        cash:      isCredit ? 0 : (tillCashBySale.get(String(s.id)) || 0),
        createdAt: s.created_at || selectedDate,
      };
    }),
    // Money taken at the counter on a credit bill of no client (a client's is
    // its payment, the Client Collection line below). The server posts no
    // cash-book row for it, so the line is shown, marked, and moves nothing.
    ...daySales.filter(s => !isVoidedBill(s) && isWalkInCreditCounter(s, recv)).map(s => ({
      id: `${s.id}-paid`, type: 'INCOME', category: 'Sale', title: 'Paid on credit bill',
      note: `Bill #${String(s.id).split('-').pop()} · not in the cash book`, method: 'CASH',
      amount: recv(s), cash: 0, createdAt: s.created_at || selectedDate,
    })),
    // Cash-book money today that is not a today's bill's till money: a later
    // collection (any bill), money on a bill raised another day, a row with
    // no bill.
    ...dayLedger.filter(r => !isCollectionReversal(r) && !isTill(r)).map(r => ({
      id: r.id, type: 'INCOME', category: 'Collection', title: 'Payment received', ...voidedMark(r.ref_id),
      note: r.ref_id ? `Bill #${String(r.ref_id).split('-').pop()} · collected later` : 'Sale money',
      method: r.mode || 'CASH',
      amount: signed(r),
      cash: isCashRow(r) ? signed(r) : 0,
      createdAt: r.created_at || r.date || selectedDate,
    })),
    ...dayCollect.map(p => ({
      id: p.id, type: 'INCOME', category: 'Collection', title: 'Client Collection',
      note: p.notes || '', method: p.payment_method || 'CASH',
      amount: Number(p.amount) || 0,
      cash: (p.payment_method || '').toUpperCase() === 'CASH' ? amt(p) : 0,
      createdAt: p.created_at || selectedDate,
    })),
    ...dayExpenses.map(e => ({
      id: e.id, type: 'EXPENSE', category: e.category || 'Expense', title: e.category || 'Expense',
      note: isLoanInterest(e) ? `${e.note} · inside the loan payment` : e.note || '', method: e.payment_method || 'CASH',
      amount: Number(e.amount) || 0, cash: -cashIfM(e.payment_method, amt(e)),
      createdAt: e.created_at || selectedDate,
    })),
    ...purchaseLines(dayPurchases, dayPurchMoney, selectedDate),
    ...daySupPays.map(p => ({
      id: p.id, type: 'EXPENSE', category: 'Supplier Payment',
      title: p.supplier_name ? `Supplier — ${p.supplier_name}` : 'Supplier Payment',
      note: p.purchase_id ? 'Order settlement' : 'On-account',
      method: p.payment_method || 'CASH',
      amount: Number(p.amount) || 0, cash: -cashIfM(p.payment_method, amt(p)),
      createdAt: p.created_at || selectedDate,
    })),
    // Money paid back to a customer: money out, its own kind (slate).
    ...dayRefunds.filter(r => String(r.direction || 'OUT').toUpperCase() === 'OUT').map(r => ({
      id: r.id, type: 'REFUND', category: 'Refund', title: r.note || 'Refund',
      note: 'Paid back', method: r.mode || 'CASH',
      amount: Number(r.amount) || 0, cash: -cashIfM(r.mode, amt(r)),
      createdAt: r.created_at || r.date || selectedDate,
    })),
    // A later collection taken back off a bill (20270230): money out.
    ...dayReversals.map(r => ({
      id: r.id, type: 'REVERSAL', category: 'Collection reversed', title: 'Collection reversed', ...voidedMark(r.ref_id),
      note: r.ref_id ? `Bill #${String(r.ref_id).split('-').pop()} · taken back off the bill` : 'Taken back off the bill',
      method: r.mode || 'CASH',
      amount: Number(r.amount) || 0, cash: isCashRow(r) ? -amt(r) : 0,
      createdAt: r.created_at || r.date || selectedDate,
    })),
    ...dayOther.map(otherLine),
  ].sort((a, b) => new Date(a.createdAt) - new Date(b.createdAt));

  // Running balance: the physical drawer only. `movesCash` says whether this
  // line changed it, so the table can draw the unchanged ones quietly.
  // Each line's `cash` is its share of cash in − cash out, so the last
  // running balance is the closing on every day.
  let running = addUp(openingBal, lateCash);
  const entriesWithBal = entries.map(e => {
    const movesCash = Math.abs(e.cash) >= 0.005;
    running = addUp(running, e.cash);
    return { ...e, runningBalance: running, movesCash };
  });

  return {
    openingBal, lateCash, closingBal, isLocked, closedAt, hasOpening, carried,
    savedPhysicalCash, savedVariance,
    cashSales, bankSales, creditSales,
    cashCollect, bankCollect,
    cashIn, bankIn, cashOut, bankOut, bankPurchPaid,
    cashExpenses, bankExpenses, cashSupPay, bankSupPay,
    cashRefunds, bankRefunds, totalRefunds,
    cashReversed, bankReversed, totalReversed,
    otherCashIn, otherCashOut,
    otherIn: entries.filter(e => e.other && e.type === 'INCOME'),
    otherOut: entries.filter(e => e.other && e.type === 'EXPENSE'),
    totalReceipts, totalExpenses, cashPurchPaid, totalPurchPaid, totalPayments,
    entries: entriesWithBal,
    sales: shownSales, expenses: dayExpenses, collect: dayCollect,
    txCount: entries.filter(e => e.type !== 'CREDIT_SALE').length,
    expenseCount: dayExpenses.length,
    collectCount: dayCollect.length,
  };
}

/** The button that opens a day with the cash carried into it (the phone's card says the same). */
export function carriedLabel({ counted, moved }) {
  if (moved) return 'Use the cash carried forward';
  return counted ? 'Use the last count' : 'Use the last closing';
}

/** Physical count minus book, to the paisa; null when nothing is entered. */
export function varianceOf(physical, closingBal) {
  if (physical === '' || physical == null) return null;
  return addUp(parseFloat(physical), -closingBal);
}

/**
 * A closed day's difference, from its day_book row. The phone's rule too
 * (shared/fixtures/day_book_closed.json). Saved rows are never rewritten.
 *   bookNow  the day's closing as the book reads now; null when it is not known.
 * The difference is the one saved with the close, which the server posted: money that
 * reached the day's book since is the next day's late cash, and is told there.
 * A day closed before 20270316, or by an older app, has no total of the cash book
 * (cash_book_total): no later day tells what came after it, and sums of that time could
 * be wrong (PR 428). Its count is compared with the book as it reads now.
 * { variance, saved, closing, closingWas }: `saved` when that is the saved difference,
 * `closing` the one it belongs to, `closingWas` the saved closing when the book reads
 * otherwise now.
 */
export function closedDayVerdict(rec, bookNow = null) {
  const num = (v) => (v == null ? null : addUp(v));
  const counted = num(rec.physical_cash);
  const was = num(rec.closing_balance);
  const kept = num(rec.variance);
  if (counted == null) return { variance: kept, saved: kept != null, closing: was, closingWas: null };
  const closing = bookNow != null && rec.cash_book_total == null ? addUp(bookNow) : was;
  const variance = closing === was && kept != null ? kept : closing == null ? null : addUp(counted, -closing);
  return {
    variance,
    saved: kept != null && variance === kept,
    closing,
    closingWas: bookNow != null && was != null && was !== addUp(bookNow) ? was : null,
  };
}

/** How a count compares with the book: tone + words, as the page has always said them. */
export function varianceLook(v, { surplusWord = 'Cash Over' } = {}) {
  if (v == null) return null;
  if (Math.abs(v) < 0.01) return { tone: 'good', label: '✓ Balanced', exact: true };
  return v > 0 ? { tone: 'info', label: surplusWord, exact: false } : { tone: 'bad', label: 'Cash Short', exact: false };
}

/** The pills beside the date line (mockups 01, 02, 04, 06). */
export function dayPills({ isLocked, hasOpening, isFuture }) {
  const out = [];
  if (isLocked) out.push({ tone: 'good', label: 'Closed' });
  if (!hasOpening && !isFuture) out.push({ tone: 'warn', label: 'Opening not set' });
  if (isFuture) out.push({ tone: 'neutral', label: 'Future date' });
  return out;
}

/**
 * Method words, the page's existing mapping: CREDIT → Credit; BANK, UPI,
 * TRANSFER, NEFT, RTGS → UPI or Bank; anything else → Cash.
 */
export function methodLabel(method = '') {
  const m = String(method || '').toUpperCase();
  if (m === 'CREDIT') return 'Credit';
  if (m === 'LOAN_EMI') return 'Loan payment';
  if (['BANK', 'UPI', 'TRANSFER', 'NEFT', 'RTGS'].includes(m)) return m === 'UPI' ? 'UPI' : 'Bank';
  return 'Cash';
}

/** Type pill for a log line: money in is green, a credit sale blue, money out red. */
export function entryPill(e) {
  if (e.type === 'CREDIT_SALE') return { tone: 'info', label: 'Credit' };
  if (e.type === 'INCOME') return { tone: 'good', label: e.category };
  // Money paid back: slate, never green (cash-refund mockup colours).
  if (e.type === 'REFUND') return { tone: 'out', label: 'Refund' };
  // A collection taken back off a bill (20270230): money out, slate too.
  if (e.type === 'REVERSAL') return { tone: 'out', label: 'Reversed' };
  return { tone: 'bad', label: e.category };
}

const WD = ['Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat'];
const MO = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
const ymdParts = (s) => {
  const m = /^(\d{4})-(\d{2})-(\d{2})/.exec(String(s || ''));
  if (!m) return null;
  const d = new Date(Date.UTC(+m[1], +m[2] - 1, +m[3]));
  return { wd: WD[d.getUTCDay()], day: +m[3], mo: MO[+m[2] - 1], y: +m[1] };
};

/**
 * Step a shop day by `n` calendar days, as strings: '2026-11-28' + 1 is
 * '2026-11-29' in every time zone. The page used to build LOCAL midnight and
 * read it back with toISOString (UTC), which east of UTC (India) lands on the
 * day before: "Next" stood still and "Previous" skipped a day.
 */
export function shiftDay(ymd, n) {
  const m = /^(\d{4})-(\d{2})-(\d{2})/.exec(String(ymd || ''));
  if (!m) return ymd;
  // Date.UTC on UTC fields only: no local zone anywhere in the round trip.
  return new Date(Date.UTC(+m[1], +m[2] - 1, +m[3] + n)).toISOString().slice(0, 10);
}

/** The shop's calendar day at `instant`, in `timeZone` (YYYY-MM-DD). */
export function shopDayOf(instant, timeZone) {
  const parts = new Intl.DateTimeFormat('en-CA', {
    timeZone, year: 'numeric', month: '2-digit', day: '2-digit',
  }).formatToParts(new Date(instant));
  const get = (t) => parts.find(p => p.type === t).value;
  return `${get('year')}-${get('month')}-${get('day')}`;
}

/** "Thu 26 Nov 2026" for a YYYY-MM-DD shop day; `year: false` drops the year. */
export function dayLabel(s, { year = true } = {}) {
  const p = ymdParts(s);
  if (!p) return '';
  return `${p.wd} ${p.day} ${p.mo}${year ? ` ${p.y}` : ''}`;
}

/** "9:12 am" in the shop's time zone, '' for a date-only value. */
export const timeLabel = (v) => formatTime(v);

/** "25 Nov 2026, 9:42 pm" for when a day was closed. */
export function closedAtLabel(v) {
  if (!v || isNaN(new Date(v).getTime())) return '';
  const time = formatTime(v);
  return time ? `${formatDate(v)}, ${time}` : formatDate(v);
}

/**
 * One row's variance and closing for History and its summary. Only the
 * selected closed row of THIS drawer (same date AND same location) has a book
 * as it reads now; every other row keeps its saved figures.
 */
export function rowVerdict(rec, bookNow = null) {
  if (!rec.is_closed) return { variance: rec.variance != null ? Number(rec.variance) : null, closing: rec.closing_balance == null ? null : addUp(rec.closing_balance) };
  const own = bookNow && rec.date === bookNow.date
    && (rec.location_id || ALL_STORES) === (bookNow.location || ALL_STORES);
  return closedDayVerdict(rec, own ? bookNow.closing : null);
}

/** History strip: the same counts and sums the page showed. */
export function historySummary(dayBook = [], { bookNow = null } = {}) {
  const rows = dayBook || [];
  const vOf = (r) => rowVerdict(r, bookNow).variance;
  const totalSales = sum(rows, r => r.total_sales);
  const totalExp = sum(rows, r => r.total_expenses);
  return {
    totalDays: rows.length,
    closedDays: rows.filter(r => r.is_closed).length,
    totalSales,
    totalExp,
    net: addUp(totalSales, -totalExp),
    discrepDays: rows.filter(r => vOf(r) != null && Math.abs(vOf(r)) >= 0.01).length,
    shortDays: rows.filter(r => vOf(r) != null && vOf(r) < -0.01).length,
  };
}

/**
 * History table rows, newest first. A figure the day_book row does not
 * hold (an open day has no totals until it is closed) is null, drawn "—".
 */
export function historyRows(dayBook = [], { today, selectedDate, bookNow = null } = {}) {
  const n = (v) => (v == null ? null : addUp(v));
  return [...(dayBook || [])]
    .sort((a, b) => b.date.localeCompare(a.date))
    .map(rec => {
      const sales = n(rec.total_sales);
      const exp = n(rec.total_expenses);
      const v = rowVerdict(rec, bookNow);
      const variance = v.variance;
      const closing = v.closing;
      return {
        key: rec.id || rec.date,
        date: rec.date,
        isToday: rec.date === today,
        isSelected: rec.date === selectedDate,
        isClosed: !!rec.is_closed,
        opening: n(rec.opening_balance),
        sales,
        expenses: exp,
        closing,
        net: sales == null && exp == null ? null : addUp(sales, -exp),
        variance,
        hasDiscrep: variance != null && Math.abs(variance) >= 0.01,
        closedAt: rec.closed_at ? formatShortDateTime(rec.closed_at) : '',
      };
    });
}
