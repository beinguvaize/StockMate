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
  return tillPrefix(item?.bill_no) || (item?.device_id && devicePrefix[item.device_id]) || null;
}

/** device_id -> prefix, from every row that has both. */
export function devicePrefixes(items) {
  const out = {};
  for (const it of items || []) {
    const p = tillPrefix(it?.bill_no);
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

export const refusalInfo = (code) => REFUSAL[code] || REFUSAL_DEFAULT;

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
    const info = refusalInfo(item.code);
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
      const diff = Math.abs(num(d.difference) ?? 0);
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
      return { title: 'Sent twice, different', sub: 'The first copy is booked; the second was kept, not booked' };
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

const METHOD_WORD = { CASH: 'Cash', UPI: 'UPI', CARD: 'Card', BANK: 'Bank', CHEQUE: 'Cheque', CREDIT: 'Credit' };
export const methodWord = (m) => METHOD_WORD[String(m || '').toUpperCase()] || (m ? String(m) : '');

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
 * Flagged bill: the booked total (till_sales.server_total, a lookup). Shift:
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
  const booked = item?.sale_id ? num(lk.tillSales?.[item.sale_id]?.server_total) : null;
  return booked === null ? null : money(booked);
}

/** The cashier's name, when it can be known: the refused bill's own
 *  cashier_id, else the booked till bill's, else the shift's. */
export function cashierOf(item, lk = {}) {
  const id = item?.payload?.cashier_id
    || (item?.sale_id && lk.tillSales?.[item.sale_id]?.cashier_id)
    || (isShift(item) && lk.shifts?.[item.ref_id]?.cashier_id)
    || null;
  return id ? (lk.users?.[id] || null) : null;
}

export const isShift = (item) => item?.op === 'SHIFT_CLOSE' || item?.op === 'SHIFT_OPEN';

/** When the bill was made (or the shift closed), else when it first came. */
export function whenOf(item, lk = {}) {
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
