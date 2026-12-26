/**
 * The refund for a return from a bill, as the server will record it.
 * ==========================================================================
 *
 * A bill made by the "GST after the order discount" rule (sales.
 * gst_after_discount, migrations 20270170 / 20270171) charged each line its
 * share of the order discount less, and GST on what was left. A return of
 * some of its units gives back what the customer paid for them:
 *
 *   share     the product's part of the discount per unit sold x units back
 *   net       units x rate - share
 *   EXCLUSIVE refund = net + GST on net   (prices were before GST)
 *   INCLUSIVE refund = net                (prices already held GST)
 *
 * The server works the same figure out from the lines it records
 * (sales_return_refund_total) and that is the one stored; this copy is what
 * the cashier sees before saving.
 *
 * A bill of a shop without GST has no such mark, but its order discount was
 * given all the same: the refund is units x rate less their part by value of
 * it (20270294; the till's rule too). Any other bill keeps the old figure:
 * units x rate, nothing more.
 *
 * Told what the server knows of the bill (`known`, readReturnBill; 20270295), the
 * bill's own GST way counts, not the shop's setting today, and a return that
 * brings back the last of the bill closes on what was paid for its goods less
 * the returns before it, so the parts add up to the bill. Only a rounding, up to
 * a rupee: a larger difference is a wrong price and stays, as on the server.
 *
 * The phone has the same function (return_refund.dart).
 */
import { orderDiscountShares, roundPaisa } from './orderDiscount';

const num = (v) => (Number.isFinite(Number(v)) ? Number(v) : 0);
const pidOf = (it) => it?.productId ?? it?.product_id ?? it?.id ?? null;
const rateOf = (it) => num(it?.rate ?? it?.price ?? it?.unitPrice ?? 0);

/**
 * The bill's lines as the return form starts with them. A line keeps its own price,
 * unrounded: a free line stays free. Only a bill that has no price on any line (saved
 * before lines kept one) gets the bill's average, total / units.
 */
export function returnableLines(sale) {
  const raw = Array.isArray(sale?.items) ? sale.items : [];
  const units = raw.reduce((a, it) => a + num(it.quantity), 0);
  const priced = raw.some((it) => rateOf(it) > 0);
  const average = !priced && units > 0 ? roundPaisa(num(sale?.totalAmount ?? sale?.total_amount) / units) : 0;
  return raw.map((it) => ({
    id: it.productId || it.id,
    name: it.name || it.productName || 'Item',
    maxQty: num(it.quantity),
    rate: rateOf(it) || average,
    taxRate: num(it.taxRate ?? it.tax_rate),
    returnQty: 0,
  }));
}

/** True when the bill was made by the GST-after-discount rule. */
export const billIsFlagged = (sale) => sale?.gst_after_discount === true || sale?.gstAfterDiscount === true;

/**
 * Per product on the bill: the GST rate it was charged (its first line's)
 * and its discount share per unit sold; `byRate` the same for each GST rate and
 * price the product was sold at (one product can be on two lines).
 */
export function billProductTerms(sale) {
  const items = Array.isArray(sale?.items) ? sale.items : [];
  const values = items.map((it) => num(it.quantity) * rateOf(it));
  const { shares } = billIsFlagged(sale)
    ? orderDiscountShares(values, sale?.discount)
    : { shares: values.map(() => 0) };
  const byPid = new Map();
  items.forEach((it, i) => {
    const pid = pidOf(it);
    if (pid == null) return;
    const taxRate = num(it.taxRate ?? it.tax_rate);
    const cur = byPid.get(pid) || { qty: 0, share: 0, taxRate, byRate: [] };
    cur.qty += num(it.quantity);
    cur.share += shares[i];
    let own = cur.byRate.find((r) => r.taxRate === taxRate && r.price === rateOf(it));
    if (!own) { own = { qty: 0, share: 0, taxRate, price: rateOf(it) }; cur.byRate.push(own); }
    own.qty += num(it.quantity);
    own.share += shares[i];
    byPid.set(pid, cur);
  });
  return byPid;
}

/** What `value` of goods goes back at in a shop without GST: less its part of the bill's discount. */
function withoutGst(sale, value) {
  const goods = (Array.isArray(sale?.items) ? sale.items : []).reduce((a, it) => a + num(it.quantity) * rateOf(it), 0);
  const d = Math.min(Math.max(roundPaisa(sale?.discount), 0), goods);
  return d > 0 && goods > 0 ? value - (d * value) / goods : value;
}

/** With these lines, is everything on the bill back? */
function allBack(sale, lines, back) {
  const left = new Map();
  for (const it of Array.isArray(sale?.items) ? sale.items : []) {
    const pid = pidOf(it);
    if (pid == null) return false;
    left.set(String(pid), (left.get(String(pid)) || 0) + num(it.quantity));
  }
  for (const [pid, q] of back) left.set(pid, (left.get(pid) || 0) - q);
  for (const l of lines) left.set(String(l.id), (left.get(String(l.id)) || 0) - l.quantity);
  return lines.length > 0 && left.size > 0 && [...left.values()].every((q) => q <= 0.0005);
}

/** As `refundOf` below; with `known`, by the bill's own way, and closing on what was paid. */
export function returnRefund(sale, lines, taxMode = 'EXCLUSIVE', known = null) {
  const r = refundOf(sale, lines, known?.way || taxMode);
  if (known?.paid == null || !allBack(sale, r.lines, known.back)) return r;
  const rest = Math.max(roundPaisa(known.paid - known.returned), 0);
  return Math.abs(r.total - rest) <= 1 ? { ...r, total: rest } : r;
}

/**
 * The terms one return line takes (sales_return_line_terms, 20270253): those
 * of the price, then the GST rate it says while they have the units; else the
 * first, in bill order, that have them; else the product's. `used` counts the units this
 * return already placed. Units returned earlier are the server's to count.
 */
function termsFor(t, line, qty, used) {
  if (!t || t.byRate.length < 2) return t;
  const said = num(line.taxRate);
  const fits = t.byRate.filter((r) => r.qty - (used.get(r) || 0) >= qty - 0.0005);
  // The server's limit is 0.00501 in exact decimals. Here 10.00501 - 10 comes out a hair
  // above it, so the difference is rounded to a billionth of a rupee first.
  const near = (r) => Math.round(Math.abs(r.price - num(line.rate)) * 1e9) <= 5010000;
  const own = fits.find((r) => near(r) && r.taxRate === said) || fits.find(near)
    || fits.find((r) => r.taxRate === said) || fits[0];
  if (!own) return t;
  used.set(own, (used.get(own) || 0) + qty);
  return own;
}

/**
 * @param sale   the bill: items [{id, quantity, rate, taxRate}], discount,
 *               gst_after_discount
 * @param lines  what is going back: [{id, quantity, rate, taxRate}]
 * @param taxMode the shop's tax mode
 * @returns {{ total, gst, mode, flagged, less, lines: [{id, quantity, rate, taxRate, share}] }}
 */
function refundOf(sale, lines, taxMode) {
  const flagged = billIsFlagged(sale);
  const mode = String(taxMode || 'EXCLUSIVE').toUpperCase();
  const terms = flagged ? billProductTerms(sale) : new Map();
  const used = new Map();
  let net = 0;
  let gstOnTop = 0;
  let gstInside = 0;
  const out = (Array.isArray(lines) ? lines : []).map((l) => {
    const qty = num(l.quantity);
    const value = qty * num(l.rate);
    const t = qty > 0 ? termsFor(terms.get(l.id), l, qty, used) : terms.get(l.id);
    const taxRate = t ? t.taxRate : num(l.taxRate);
    const share = t && t.qty > 0 && t.share > 0 ? Math.min(roundPaisa((qty * t.share) / t.qty), value) : 0;
    const lineNet = value - share;
    net += lineNet;
    if (taxRate > 0) {
      gstOnTop += lineNet * (taxRate / 100);
      gstInside += lineNet - lineNet / (1 + taxRate / 100);
    }
    return { id: l.id, quantity: qty, rate: num(l.rate), taxRate, share };
  });
  if (!flagged) {
    const value = out.reduce((a, l) => a + l.quantity * l.rate, 0);
    const total = roundPaisa(mode === 'NONE' ? withoutGst(sale, value) : value);
    return { total, gst: 0, mode, flagged, less: roundPaisa(roundPaisa(value) - total), lines: out };
  }
  const less = roundPaisa(out.reduce((a, l) => a + l.share, 0));
  if (mode === 'NONE') return { total: roundPaisa(net), gst: 0, mode, flagged, less, lines: out };
  if (mode === 'INCLUSIVE') return { total: roundPaisa(net), gst: roundPaisa(gstInside), mode, flagged, less, lines: out };
  const gst = roundPaisa(gstOnTop);
  return { total: roundPaisa(roundPaisa(net) + gst), gst, mode, flagged, less, lines: out };
}
