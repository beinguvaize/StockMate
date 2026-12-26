/**
 * Till bills: the owner's list of bills the desktop till sent that the
 * server refused, or booked and flagged (server: 20270184_till_sales.sql,
 * till_exceptions_list / till_exception_resolve; docs/till-server-contract.md
 * section 10). Pure helpers, no React and no network: the screens, the menu
 * count and the Sales banner all read through these.
 *
 * Wording and order are the approved mockup's
 * (rust-desktop-plan/till-attention-screens.html, web boards).
 */
import { formatCurrency, formatTime, formatShortDateTime, getAppTimezone } from './utils';

// ── who may see it ────────────────────────────────────────────────────────
// The client copy of till_can_review() (20270184): the owner or a platform
// admin; never a STAFF / SALES / INVENTORY / DRIVER template login; any other
// (custom) login only with sales.edit. The server checks again on every call,
// so this only decides whether to ASK; an inactive login is refused there.
const TEMPLATE_ROLES = ['STAFF', 'SALES', 'INVENTORY', 'DRIVER'];

export function canReviewTillBills(user) {
  if (!user) return false;
  const roles = Array.isArray(user.roles) ? user.roles : (user.role ? [user.role] : []);
  if (roles.includes('GLOBAL_ADMIN') || roles.includes('OWNER')) return true;
  if (roles.some((r) => TEMPLATE_ROLES.includes(r))) return false;
  const edit = user.permissions?.sales?.edit;
  return edit === true || edit === 'true';
}

// ── the menu count ────────────────────────────────────────────────────────
/**
 * { label, tone } for the count beside "Till bills", or null for none.
 * Red while any bill is refused, amber when only flagged, gone at 0 or while
 * unknown (as the low-stock count beside Inventory).
 */
export function tillMenuBadge(summary) {
  const n = Number(summary?.openCount);
  if (!summary?.hasTill || !Number.isFinite(n) || n <= 0) return null;
  return {
    label: n > 999 ? '999+' : String(Math.round(n)),
    tone: Number(summary.refusedOpen) > 0 ? 'bad' : 'warn',
  };
}

/** The Sales banner shows only while a refused bill is open (decision 3:
 *  flagged-only shops see the menu count and nothing else). */
export const showsRefusedBanner = (summary) => !!summary?.hasTill && Number(summary?.refusedOpen) > 0;

export function refusedBannerText(summary) {
  const refused = Math.max(0, Number(summary?.refusedOpen) || 0);
  const flagged = Math.max(0, (Number(summary?.openCount) || 0) - refused);
  const head = refused === 1
    ? '1 bill from your tills was refused. It is not in your sales yet.'
    : `${refused} bills from your tills were refused. They are not in your sales yet.`;
  const tail = flagged > 0 ? ` ${flagged} more ${flagged === 1 ? 'is' : 'are'} booked but flagged.` : '';
  return head + tail;
}

// ── one row ───────────────────────────────────────────────────────────────
export const isRefused = (item) => item?.kind === 'REFUSED';

const num = (v) => {
  if (v === null || v === undefined || v === '') return null;
  const n = Number(v);
  return Number.isFinite(n) ? n : null;
};
const money = (v) => formatCurrency(num(v) ?? 0);
const qty = (v) => {
  const n = num(v);
  if (n === null) return '';
  return Number.isInteger(n) ? String(n) : String(Math.round(n * 1000) / 1000);
};

/** "C1" from "C1/26-27/1482"; null when the number has no prefix. */
export function tillPrefix(billNo) {
  const m = /^([A-Za-z][0-9]{1,3})\//.exec(String(billNo || ''));
  return m ? m[1].toUpperCase() : null;
}

/**
 * The till a row came from. Bill rows carry it in their number; a shift row
 * has only the device id, so the prefix is borrowed from any other row of the
 * same device. `null` = not known (shown as a plain "Till").
 */
export function tillOf(item, devicePrefix = {}) {
  // A return may be made on another till than its bill: its own device decides.
  // A refused one has it only in what the till sent.
  const own = item?.op === 'RETURN' ? item.device_id || item.payload?.device_id : null;
  if (own) return devicePrefix[own] || null;
  return tillPrefix(item?.bill_no) || (item?.device_id && devicePrefix[item.device_id]) || null;
}

/** device_id -> prefix, from every row that has both. */
export function devicePrefixes(items) {
  const out = {};
  for (const it of items || []) {
    const p = it?.op === 'RETURN' ? null : tillPrefix(it?.bill_no);   // a return's number is its bill's
    if (p && it.device_id && !out[it.device_id]) out[it.device_id] = p;
  }
  return out;
}

const OP_WORD = { VOID: 'Void', RETURN: 'Return', SHIFT_OPEN: 'Shift open', SHIFT_CLOSE: 'Shift close' };

/** The bill column: its number, or what the row is when it has none. */
export function billLabel(item) {
  if (item?.op === 'SHIFT_CLOSE' || item?.op === 'SHIFT_OPEN') return OP_WORD[item.op];
  const no = item?.bill_no || item?.payload?.bill_no || '';
  if (item?.op === 'VOID' || item?.op === 'RETURN') return no ? `${OP_WORD[item.op]} of ${no}` : OP_WORD[item.op];
  return no || 'Bill';
}

/**
 * The server files a refused return without its bill's number, only its id.
 * Fill the number in from the bill (`billNos`: id -> number), or from the
 * bill's own row in this list when the server refused the bill as well
 * (`bill_listed`).
 */
const lacksBillNo = (item) => item?.op === 'RETURN' && !item.bill_no && !!item.sale_id;

export const billsWithoutNumber = (items) => [...new Set((items || []).filter(lacksBillNo).map((it) => String(it.sale_id)))];

export function withBillNos(items, billNos = {}) {
  const inList = {};
  for (const it of items || []) {
    const no = it?.op !== 'RETURN' && (it?.bill_no || it?.payload?.bill_no);
    if (no && it.sale_id) inList[it.sale_id] = no;
  }
  return (items || []).map((it) => {
    if (it?.op !== 'RETURN' || !it.sale_id) return it;
    const no = it.bill_no || billNos[it.sale_id] || inList[it.sale_id];
    const listed = !!inList[it.sale_id];
    return no || listed ? { ...it, bill_no: no, bill_listed: listed } : it;
  });
}

// NEGATIVE_STOCK_BLOCKED: <name> has <have> in stock and this bill needs <want>
const STOCK_MSG = /^NEGATIVE_STOCK_BLOCKED:\s*(.+?) has (-?[0-9.]+) in stock and this bill needs (-?[0-9.]+)\s*$/;

export function parseStockRefusal(message) {
  const m = STOCK_MSG.exec(String(message || ''));
  if (!m) return null;
  return { name: m[1], have: num(m[2]), want: num(m[3]) };
}

// Per refusal code: the short reason (list), its grey second line, and what
// to do (panel). Codes from docs/till-server-contract.md section 6.
const SEND_AGAIN = 'Then on the till, open Waiting bills, pick this bill and choose Send again. It books itself and leaves this list.';
const REFUSAL = {
  NEGATIVE_STOCK_BLOCKED: { title: 'Not enough stock', sub: 'Your shop stops sales below zero',
    todo: ['Add the stock for the item (a purchase or a stock count).', SEND_AGAIN] },
  CREDIT_LIMIT_EXCEEDED: { title: 'Customer is over their credit limit', sub: 'The till was online, so the limit was kept',
    todo: ['Collect a payment from the customer, or raise their limit on the client.', SEND_AGAIN] },
  BILL_NO_TAKEN: { title: 'Bill number already used', sub: null,
    todo: ['Two bills cannot share a number. Call support with the code below.'] },
  TILL_CUSTOMER_UNKNOWN: { title: 'Customer not on the server yet', sub: 'The till had not sent the customer first',
    todo: ['Open the till and let it connect, so it sends the customer first.', SEND_AGAIN] },
  TILL_PRODUCT_UNKNOWN: { title: 'An item is not in your products', sub: 'The bill names an item this shop does not have',
    todo: ['Check the item on the till. If it was deleted here by mistake, call support with the code below.'] },
  TILL_UNPAID_NEEDS_CUSTOMER: { title: 'Money owed with no customer named', sub: 'A bill with money still to pay needs a customer',
    todo: ['On the till, add the customer to the bill, then send it again.'] },
  TILL_LOCATION_UNKNOWN: { title: 'Stock location not found', sub: 'The till names a location this shop does not have',
    todo: ['Check the till\'s stock location in its settings, then send it again.'] },
  TILL_DEVICE_UNKNOWN: { title: 'Till not registered to this shop', sub: null,
    todo: ['Sign the till in to this shop again. If it still happens, call support with the code below.'] },
  TILL_BILL_SERIES_MISMATCH: { title: 'Bill number not in this till\'s series', sub: null,
    todo: ['Call support with the code below.'] },
  BILL_NO_INVALID: { title: 'Bill number not in the right form', sub: null, todo: ['Call support with the code below.'] },
  BILL_NO_WRONG_YEAR: { title: 'Bill number has the wrong year', sub: 'The year in the number is not the bill\'s year',
    todo: ['Check the date and time on the till PC, then call support with the code below.'] },
  BILL_NO_UNKNOWN_SERIES: { title: 'Bill number series not known', sub: null, todo: ['Call support with the code below.'] },
  TILL_SALE_ID_TAKEN: { title: 'Bill id already used', sub: null, todo: ['Call support with the code below.'] },
  TILL_BILL_INVALID: { title: 'The bill was incomplete', sub: null,
    todo: ['Call support with the code below. The server\'s words are shown above.'] },
  ACCESS_DENIED: { title: 'The till was not allowed to send this', sub: 'Its login has no access to this shop',
    todo: ['Sign the till in again with a login of this shop, then send it again.'] },
};
const REFUSAL_DEFAULT = { title: 'The server refused this', sub: null,
  todo: ['Call support with the code below. The server\'s words are shown above.'] };

const METHOD_WORD = { CASH: 'Cash', UPI: 'UPI', CARD: 'Card', BANK: 'Bank', CHEQUE: 'Cheque', CREDIT: 'Credit' };
export const methodWord = (m) => METHOD_WORD[String(m || '').toUpperCase()] || (m ? String(m) : '');

// ── a refused return: the customer has usually been paid already ──────────
const refundMethod = (item) => String(item?.payload?.refund_method || item?.detail?.refund_method || '').toUpperCase();

/** What the till did with the money, as far as the return says. */
function returnMoney(item) {
  const m = refundMethod(item);
  const amount = num(item?.payload?.client_total);
  const what = amount === null ? 'Money' : money(amount);
  const on = item?.bill_no ? ` on bill ${item.bill_no}` : '';
  if (m === 'CREDIT') return { sub: `The customer was given credit on the till${item?.bill_no ? `, bill ${item.bill_no}` : ''}`, left: null };
  if (m === 'CASH') return { sub: `${what} cash already paid out${on}`, left: `${what} left the drawer and is not in your books.` };
  if (m) return { sub: `${what} already paid back by ${methodWord(m)}${on}`, left: `${what} went back by ${methodWord(m)} and is not in your books.` };
  return { sub: `The till may already have paid this out${on}`, left: 'If the till paid the money out, it is not in your books.' };
}

const RETURN_REFUSAL = {
  TILL_RETURN_TOO_MANY: { title: 'already returned', todo: ({ left }) => [
    'These goods were already returned, on another till or on the web.',
    left ? `Check the bill's returns and the drawer. ${left}` : 'Check the bill\'s returns. The credit given on the till is not in your books.',
    left && 'If the same goods were paid back twice by mistake, ask the customer for the money.',
  ] },
  TILL_RETURN_ON_VOID: { title: 'the bill was voided', todo: ({ left }) => [
    'The bill was voided or deleted before this return arrived.',
    left ? `Check whether the customer got the money twice. ${left}` : 'The credit given on the till is not in your books.',
  ] },
  TILL_SALE_UNKNOWN: { title: 'its bill is not on the server', todo: ({ left }, item) => [
    item.bill_listed ? 'Look for the bill in this list and settle it first.'
      : 'Its bill is not in this list either. Let the till that made the bill connect and send its waiting bills.',
    'After that, send the return again from the till.',
    left,
  ] },
  TILL_RETURN_NOT_ON_BILL: { title: 'the item is no longer on the bill', todo: ({ left }) => [
    'The bill was changed after the sale. Compare it with the customer\'s receipt.',
    left,
  ] },
  REFUND_NOT_ALLOWED: { title: 'this login may not pay money back', todo: ({ left }) => [
    'Only the owner, or a login allowed to edit Sales, can pay money back.',
    'Give the login that right, or sign the till in with one that has it. After that, send the return again from the till.',
    left,
  ] },
};

/** Refused as unpaid, though the till took the bill's whole total: the
 *  server's total was higher. The customer owes nothing. */
export function paidInFullOnTill(item) {
  if (!isRefused(item) || item.code !== 'TILL_UNPAID_NEEDS_CUSTOMER') return false;
  const total = num(item.payload?.client_total);
  const pays = Array.isArray(item.payload?.payments) ? item.payload.payments : [];
  const paid = pays.reduce((s, p) => s + (String(p?.method).toUpperCase() === 'CREDIT' ? 0 : num(p?.amount) ?? 0), 0);
  return total !== null && total > 0 && Math.round(paid * 100) >= Math.round(total * 100);
}

/** { title, sub, todo } of a refused row. */
export function refusalInfo(item) {
  if (paidInFullOnTill(item)) {
    return {
      title: 'Paid in full on the till, but our total is higher',
      sub: `The customer paid ${money(item.payload.client_total)}. The server worked out a higher total, so the bill is not booked yet`,
      todo: ['The customer owes nothing: do not ask for more money.',
        'This happens when the shop\'s GST setting was changed after the bill was made.',
        'The bill stays here and is not lost. Call support with the code below.'],
    };
  }
  const ret = item?.op === 'RETURN' ? RETURN_REFUSAL[item.code] : null;
  if (ret) {
    const m = returnMoney(item);
    return { title: ret.title, sub: m.sub, todo: ret.todo(m, item).filter(Boolean) };
  }
  return REFUSAL[item?.code] || REFUSAL_DEFAULT;
}

// ── flags with figures ────────────────────────────────────────────────────
/** Till's total less the server's. The server sends the difference for a bill
 *  and only the two totals for a return. */
export function totalDifference(detail) {
  const d = num(detail?.difference);
  if (d !== null) return d;
  const c = num(detail?.client_total); const s = num(detail?.server_total);
  return c === null || s === null ? 0 : Math.round((c - s) * 100) / 100;
}

/**
 * A till's return above what its bill had left to give back (20270253): the
 * server books what was left. `over` is what the till gave above that; the
 * server books it nowhere. `unpaid`: not the bill but the money paid on it
 * was the limit (a walk-in bill not paid in full). null = not such a return.
 */
export function returnCut(item) {
  const d = item?.detail || {};
  if (item?.op !== 'RETURN' || item.kind !== 'TOTAL_DIFFERS' || num(d.goods_value) === null) return null;
  const over = totalDifference(d);
  if (item.code !== 'REFUND_CUT' && over <= 0) return null;
  return { goods: num(d.goods_value), booked: num(d.server_total), paid: num(d.client_total), over, method: refundMethod(item), unpaid: d.limited_by === 'PAID' };
}

const GST_WAY = { EXCLUSIVE: 'GST added on top', INCLUSIVE: 'GST inside the price', NONE: 'no GST' };
export const gstWayWord = (m) => GST_WAY[m] || 'another GST setting';

const NOT_COUNTED = {
  OTHER_TILL: 'It names the shift of another till',
  NO_DEVICE: 'It names a shift, but not its till',
  UNKNOWN: 'It names a shift the server does not have',
};
export const notCountedReason = (detail) => NOT_COUNTED[detail?.reason] || 'Its shift could not be found';

const attemptsNote = (item) => (Number(item?.attempts) > 1 ? `sent ${item.attempts} times` : null);

/**
 * The plain reason for one row: { title, sub }. Built from code + detail,
 * never the raw server message (that is shown, small, in the panel).
 * `lk` = lookups: { clients: {id: name} }.
 */
export function describeItem(item, lk = {}) {
  const d = item?.detail || {};
  const sentNote = attemptsNote(item);
  const join = (...xs) => xs.filter(Boolean).join(' · ');

  if (isRefused(item)) {
    const info = refusalInfo(item);
    const prefix = item.op && item.op !== 'SALE' ? `${OP_WORD[item.op] || 'Item'} refused: ` : '';
    if (item.code === 'NEGATIVE_STOCK_BLOCKED') {
      const s = parseStockRefusal(item.message);
      if (s) {
        const title = (s.have ?? 0) <= 0 ? `${s.name} had no stock left` : `${s.name} had only ${qty(s.have)} in stock`;
        return { title: prefix + title, sub: join(info.sub, sentNote) };
      }
    }
    if (item.code === 'BILL_NO_TAKEN') {
      const no = item.bill_no || item.payload?.bill_no;
      return { title: prefix + info.title, sub: join(no ? `Another bill of this shop has ${no}` : null, sentNote) };
    }
    return { title: prefix + info.title, sub: join(info.sub, sentNote) };
  }

  switch (item?.kind) {
    case 'STOCK_BELOW_ZERO': {
      const lines = Array.isArray(d.lines) ? d.lines : [];
      const first = lines[0];
      const more = lines.length > 1 ? ` and ${lines.length - 1} more` : '';
      return {
        title: 'Sold more than the stock showed',
        sub: first ? `${first.name || 'An item'}: sold ${qty(first.sold)}, books had ${qty(Math.max(0, num(first.had) ?? 0))}${more}` : null,
      };
    }
    case 'CREDIT_LIMIT_PASSED': {
      const who = (d.customer_id && lk.clients?.[d.customer_id]) || 'The customer';
      const owes = (num(d.owed_before) ?? 0) + (num(d.this_bill_adds) ?? 0);
      return { title: 'Customer passed credit limit', sub: `${who} now owes ${money(owes)}, limit ${money(d.limit)}` };
    }
    case 'TOTAL_DIFFERS': {
      const by = totalDifference(d);
      const diff = Math.abs(by);
      const cut = returnCut(item);
      if (cut) {
        if (cut.over <= 0) return { title: cut.unpaid ? 'Return cut to what was left of the money paid' : 'Return cut to what the bill had left', sub: `Goods worth ${money(cut.goods)}; ${money(cut.booked)} was booked` };
        return cut.method === 'CREDIT'
          ? { title: `Till gave ${money(diff)} more credit than the bill had left`, sub: `Tell the customer; ${money(cut.booked)} was booked` }
          : { title: `Till paid ${money(diff)} more than ${cut.unpaid ? 'was left of the money paid' : 'the bill had left'}`, sub: `Enter it by hand; ${money(cut.booked)} was booked` };
      }
      if (item.op === 'RETURN') {
        const more = by >= 0 ? 'more' : 'less';
        if (!refundMethod(item)) {   // cash, UPI or credit: the server does not say
          return { title: `Till's refund was ${money(diff)} ${more}`, sub: `Till said ${money(d.client_total)}; ${money(d.server_total)} was booked` };
        }
        return {
          title: refundMethod(item) === 'CREDIT' ? `Till gave ${money(diff)} ${more} credit` : `Till paid back ${money(diff)} ${more}`,
          sub: `Till ${refundMethod(item) === 'CREDIT' ? 'gave' : 'paid'} ${money(d.client_total)}; ${money(d.server_total)} was booked`,
        };
      }
      return {
        title: `Till's total was ${money(diff)} different`,
        sub: `Till said ${money(d.client_total)}; the server's total was booked ${money(d.server_total)}`,
      };
    }
    case 'TENDER_BOOKED_DIFFERENTLY': {
      const pays = Array.isArray(d.payments) ? d.payments : [];
      const split = pays.length > 1;
      const said = pays.map((p) => `${money(p.amount)} ${methodWord(p.method)}`).join(' + ');
      const title = split ? 'Split payment booked as one'
        : d.booked_as === 'CREDIT' ? 'Part paid on a credit bill'
        : 'Paid more than the bill';
      return { title, sub: said ? `${said} booked as ${methodWord(d.booked_as)}` : null };
    }
    case 'SALE_TIME_NOT_KEPT':
      return { title: 'Bill time not kept', sub: d.booked_date ? `Booked on ${formatShortDateTime(d.booked_date)}; the time is when it arrived` : 'The time is when it arrived' };
    case 'DUPLICATE_DIFFERS':
      return { title: item.op === 'RETURN' ? 'Return sent twice, different' : 'Sent twice, different', sub: 'The first copy is booked; the second was kept, not booked' };
    case 'SHIFT_NOT_COUNTED':
      return { title: 'Not counted in any shift', sub: notCountedReason(d) };
    case 'GST_SETTING_CHANGED':
      return { title: 'GST setting changed after this bill was made',
        sub: `Made with ${gstWayWord(d.sold_in)}; the shop now has ${gstWayWord(d.shop_now)}` };
    case 'REFUND_NOT_ALLOWED': {
      const who = (d.login && lk.users?.[d.login]) || 'A login';
      return { title: 'Paid back by a login that may not', sub: `${who} paid back ${money(d.amount)}${d.refund_method ? ` (${methodWord(d.refund_method)})` : ''}; it is booked` };
    }
    case 'SHIFT_DIFFERENCE': {
      const cash = shiftLine(d, 'CASH');
      const prov = d.provisional ? 'Not final yet' : null;
      return {
        title: 'Drawer count did not match',
        sub: join(cash ? `Expected ${money(cash.expected)} cash, counted ${money(cash.counted)}` : null, prov),
      };
    }
    default:
      return { title: 'Worth a look', sub: null };
  }
}

/** One payment method's expected / counted / difference from a shift flag. */
export function shiftLine(detail, method) {
  const e = num(detail?.expected_server?.[method]);
  const c = num(detail?.counted?.[method]);
  const df = num(detail?.difference?.[method]);
  if (e === null && c === null && df === null) return null;
  return { method, expected: e ?? 0, counted: c ?? 0, difference: df ?? ((c ?? 0) - (e ?? 0)) };
}

/** Every method in a shift flag, cash first. */
export function shiftLines(detail) {
  const keys = new Set([
    ...Object.keys(detail?.expected_server || {}),
    ...Object.keys(detail?.counted || {}),
    ...Object.keys(detail?.difference || {}),
  ]);
  const order = ['CASH', 'UPI', 'CARD', 'BANK', 'CHEQUE'];
  return [...keys].sort((a, b) => (order.indexOf(a) + 99 * (order.indexOf(a) < 0)) - (order.indexOf(b) + 99 * (order.indexOf(b) < 0)))
    .map((k) => shiftLine(detail, k)).filter(Boolean);
}

/**
 * The amount column. Refused: the till's own total (the bill is not booked).
 * Flagged bill: the booked total (till_sales.server_total, a lookup). Flagged
 * return: the refund that was booked, never its bill's total. Shift:
 * the cash difference in words. `null` = not known; the cell stays empty.
 */
export function amountOf(item, lk = {}) {
  if (isRefused(item)) {
    const t = num(item?.payload?.client_total);
    return t === null ? null : money(t);
  }
  if (item?.kind === 'SHIFT_DIFFERENCE') {
    const cash = shiftLine(item.detail, 'CASH');
    if (!cash || !cash.difference) return null;
    return `Cash ${money(Math.abs(cash.difference))} ${cash.difference < 0 ? 'short' : 'over'}`;
  }
  if (item?.kind === 'CREDIT_LIMIT_PASSED') {
    const d = item.detail || {};
    const over = (num(d.owed_before) ?? 0) + (num(d.this_bill_adds) ?? 0) - (num(d.limit) ?? 0);
    if (over > 0) return money(over);
  }
  if (item?.op === 'RETURN') {
    const back = num(item.detail?.server_total) ?? num(item.detail?.amount);
    return back === null ? null : money(back);
  }
  const booked = item?.sale_id ? num(lk.tillSales?.[item.sale_id]?.server_total) : null;
  return booked === null ? null : money(booked);
}

/** The cashier's name, when it can be known: the refused bill's own
 *  cashier_id, else the booked till bill's, else the shift's. */
export function cashierOf(item, lk = {}) {
  // A return is often made by someone else than its bill: never the bill's cashier.
  const id = item?.payload?.cashier_id || item?.detail?.login
    || (item?.op !== 'RETURN' && item?.sale_id && lk.tillSales?.[item.sale_id]?.cashier_id)
    || (isShift(item) && lk.shifts?.[item.ref_id]?.cashier_id)
    || null;
  return id ? (lk.users?.[id] || null) : null;
}

export const isShift = (item) => item?.op === 'SHIFT_CLOSE' || item?.op === 'SHIFT_OPEN';

/** When the bill was made (or the shift closed), else when it first came. */
export function whenOf(item, lk = {}) {
  // A return: its own time, else when it arrived; never its bill's time.
  if (item?.op === 'RETURN') return item.payload?.returned_at || item.first_at || null;
  return item?.payload?.billed_at
    || (item?.sale_id && lk.tillSales?.[item.sale_id]?.billed_at)
    || (isShift(item) && lk.shifts?.[item.ref_id]?.closed_at)
    || item?.first_at || null;
}

const dayKey = (d) => new Intl.DateTimeFormat('en-CA', {
  timeZone: getAppTimezone(), year: 'numeric', month: '2-digit', day: '2-digit',
}).format(d);

/** "Today, 11:42 am" / "Yesterday, 9:05 pm" / "2 Oct, 4:30 pm". */
export function whenLabel(value, now = new Date()) {
  if (!value) return '';
  const d = new Date(value);
  if (isNaN(d.getTime())) return '';
  const k = dayKey(d);
  if (k === dayKey(now)) return `Today, ${formatTime(d)}`;
  if (k === dayKey(new Date(now.getTime() - 86400000))) return `Yesterday, ${formatTime(d)}`;
  return formatShortDateTime(d.toISOString());
}

/** How long it has waited: now − first_at, "15 min", "2 h", "3 d". */
export function waitingLabel(firstAt, now = new Date()) {
  const t = new Date(firstAt).getTime();
  if (!Number.isFinite(t)) return '';
  const mins = Math.max(0, Math.floor((now.getTime() - t) / 60000));
  if (mins < 60) return `${Math.max(1, mins)} min`;
  const h = Math.floor(mins / 60);
  if (h < 48) return `${h} h`;
  return `${Math.floor(h / 24)} d`;
}

/** A short support reference from the row's id: "7f3a-91c2". */
export const supportRef = (id) => {
  const hex = String(id || '').replace(/-/g, '');
  return hex.length >= 8 ? `${hex.slice(0, 4)}-${hex.slice(4, 8)}` : String(id || '');
};

// ── the list ──────────────────────────────────────────────────────────────
export const FILTERS = ['open', 'refused', 'flagged', 'done'];

/** Which rows a filter shows, and the till filter ('all' or a prefix). */
export function filterItems(items, { filter = 'open', till = 'all', devicePrefix = {} } = {}) {
  return (items || []).filter((it) => {
    if (filter === 'done') { if (it.status !== 'RESOLVED') return false; }
    else {
      if (it.status !== 'OPEN') return false;
      if (filter === 'refused' && !isRefused(it)) return false;
      if (filter === 'flagged' && isRefused(it)) return false;
    }
    if (till !== 'all' && tillOf(it, devicePrefix) !== till) return false;
    return true;
  });
}

/** Refused first (their own group), then flagged; each newest first. */
export function groupItems(items) {
  const byNewest = (a, b) => String(b.last_at || '').localeCompare(String(a.last_at || ''));
  const refused = (items || []).filter(isRefused).sort(byNewest);
  const flagged = (items || []).filter((i) => !isRefused(i)).sort(byNewest);
  return [
    ...(refused.length ? [{ key: 'refused', label: 'Refused · not in your books', items: refused }] : []),
    ...(flagged.length ? [{ key: 'flagged', label: 'Flagged · booked, worth a look', items: flagged }] : []),
  ];
}

/** Every till prefix seen in the rows, for the "All tills" choice. */
export function tillsIn(items, devicePrefix = {}) {
  return [...new Set((items || []).map((i) => tillOf(i, devicePrefix)).filter(Boolean))].sort();
}

/** The ids the list needs names / figures for. */
export function lookupIds(items) {
  const products = new Set(); const clients = new Set(); const users = new Set();
  const sales = new Set(); const shifts = new Set();
  for (const it of items || []) {
    const p = it.payload || {};
    for (const l of Array.isArray(p.lines) ? p.lines : []) if (l?.product_id) products.add(String(l.product_id));
    if (p.customer_id) clients.add(String(p.customer_id));
    if (p.cashier_id) users.add(String(p.cashier_id));
    if (it.detail?.customer_id) clients.add(String(it.detail.customer_id));
    if (it.detail?.login) users.add(String(it.detail.login));
    if (!isRefused(it) && it.sale_id) sales.add(String(it.sale_id));
    if (isShift(it) && it.ref_id) shifts.add(String(it.ref_id));
  }
  return { products: [...products], clients: [...clients], users: [...users], sales: [...sales], shifts: [...shifts] };
}

/**
 * The product a NEGATIVE_STOCK_BLOCKED refusal is about: the line whose name
 * (on the bill, else the product's own) matches the server's message.
 */
export function refusedProductId(item, lk = {}) {
  if (item?.code !== 'NEGATIVE_STOCK_BLOCKED') return null;
  const s = parseStockRefusal(item.message);
  const lines = Array.isArray(item.payload?.lines) ? item.payload.lines : [];
  if (s) {
    const want = s.name.trim().toLowerCase();
    const hit = lines.find((l) => String(l?.name || lk.products?.[l?.product_id] || '').trim().toLowerCase() === want);
    if (hit) return String(hit.product_id);
  }
  return lines.length === 1 && lines[0]?.product_id ? String(lines[0].product_id) : null;
}

/** "How it was closed", from the free-text note the server keeps. */
export function dealtWithLabel(item) {
  const note = String(item?.resolution_note || '').trim();
  if (note === 'Accepted when sent again') return 'Booked when sent again';
  if (note === 'Count matched once every bill arrived') return 'Count matched once every bill arrived';
  if (isRefused(item)) return note ? `Set aside: ${note}` : 'Set aside';
  return note ? `Seen: ${note}` : 'Marked as seen';
}

/**
 * The words for a failed set aside / mark as seen. A server refusal carries
 * its own reason; no answer at all may still have gone through, so it says
 * so (the call is safe to repeat: the server answers duplicate:true).
 */
export function writeErrorText(err) {
  const msg = String(err?.message || err || '').trim();
  const transport = !err?.code && /fetch|network|timed? ?out|abort|failed to fetch|load failed/i.test(msg);
  if (transport || !msg) return 'No answer from the server. It may have gone through: check again, or try once more (it is safe to repeat).';
  return `The server said: ${msg}`;
}
