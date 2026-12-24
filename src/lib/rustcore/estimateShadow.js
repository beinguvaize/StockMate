/**
 * The Rust core as a silent second opinion on a quotation, proforma, delivery
 * challan or Invoice only: the totals the New document page works out
 * (lib/documentTotals) against the core's copy of the same rule on exact
 * numbers (desktop-rs/core/src/estimate.rs). The server has no rule for these:
 * it stores the figures the web sends, so there is no server answer to hold
 * either to. Same promises and the same switch as shadow.js: the demo shop and
 * the browser flag only, fire and forget, never throws, shows nothing, changes
 * nothing, calls no server.
 */
import { shadowEnabled, corePrice, exactScaled, runShadow, coreUsable } from './shadow';
import { browserStorage } from './flag';

export const paise = (n) => Math.round(Number((Number(n) || 0).toFixed(2)) * 100) || 0;

/** A typed amount as plain decimal text, undefined for nothing, null if the core cannot take it. */
function typed(v, maxIntDigits) {
  const n = Number(v) || 0;
  if (n === 0) return undefined;
  const t = String(n);
  const m = /^(\d+)(?:\.\d{1,18})?$/.exec(t);
  return m && m[1].length <= maxIntDigits ? t : null;
}

/** Pack sizes to look for: whole numbers to 1,000 and parts to the gram; with a GST rate taken out as well, 1,000 x 140 (40%). */
const PACK_SIZES = 1000;
const MAX_PER = 140000;

/** The simplest fraction n/d (smallest d) from lowN/lowD to highN/highD, all BigInt. */
function simplest(lowN, lowD, highN, highD) {
  const zero = BigInt(0); const one = BigInt(1);
  let [n0, d0, n, d] = [zero, one, one, zero];
  let [ln, ld, hn, hd] = [lowN, lowD, highN, highD];
  for (;;) {
    const whole = ln / ld;
    const rest = ln - whole * ld;
    if (rest === zero || whole < hn / hd) {
      const last = rest === zero ? whole : whole + one;
      return [last * n + n0, last * d + d0];
    }
    [n0, d0, n, d] = [n, d, whole * n + n0, whole * d + d0];
    [ln, ld, hn, hd] = [hd, hn - whole * hd, ld, rest];
  }
}

/** Dividing (by a pack, by 1 + GST) moves a number by at most this share of it: 6 half steps of a double. */
const STEP = 6;

/**
 * The price of one piece out of a pack is made by dividing: 926.50 for 3 is kept
 * as 308.8333333333333. The web multiplies that back to what the shop means; the
 * core, on exact digits, falls a hair short. So it is given the fraction the
 * number was made from: { paise, per }, here 92650 paise for 3. A pack of a part
 * is one too (100 for 0.15 kg is 2,000 for 3 kg), and so is a price with GST taken
 * out (100 / 1.18 is 5,000 for 59).
 *
 * It is the fraction with the smallest `per` that the number can have come from:
 * - null: use the digits. The price was typed, or no pack gives it.
 * - { unsure: true }: another pack fits these digits as well. Not guessed: the
 *   document is not compared (skip reason 'pack-price').
 * Which prices those are: desktop-rs/core/CONVENTIONS.md, "Pack prices".
 *
 * Documents only. A bill's digits go as they are, because the server multiplies
 * quantity by that price for the bill's GST, for refunds and for till bills. (The
 * total of a web or phone bill it stores as sent.)
 */
export function packPriceOf(price) {
  const v = Number(price);
  const text = String(v);
  if (!(v < 1e8) || !/^\d+\.\d{5,}$/.test(text)) return null;
  if (text.replace('.', '').replace(/^0+/, '').length <= 12) return null; // typed: a division fills 15 to 17 digits
  // v exactly, as top / 2^shift.
  let shift = 0; let top = v;
  while (!Number.isInteger(top)) { top *= 2; shift += 1; }
  const n = BigInt(top) * BigInt(100); // in paise
  const half = BigInt(2) ** BigInt(53);
  const den = (BigInt(1) << BigInt(shift)) * half;
  const [paise, per] = simplest(n * (half - BigInt(STEP)), den, n * (half + BigInt(STEP)), den).map(Number);
  if (per > MAX_PER || !Number.isSafeInteger(paise)) return null;
  // Two fractions differ by at least 1 / (per x other per): no other fits when the reach is less.
  const reach = (2 * STEP * v * 100) / 2 ** 53;
  const alone = (others) => reach * per * others < 1;
  return (per <= PACK_SIZES && alone(PACK_SIZES)) || alone(MAX_PER) ? { paise, per } : { unsure: true };
}

/** corePrice, but a price of Rs 1 crore to 10 crore for one piece goes as text: the core takes `price_e4` only to Rs 1 crore. */
function documentPrice(rate) {
  const p = corePrice(rate);
  if (!(p?.price_e4 > 1e11)) return p;
  return Number(rate) < 1e8 ? { price: String(Number(rate)) } : null;
}

/** The builder's lines as the core's JSON, or { skip: reason }. */
export function toCoreEstimate(lines, { gstOn = true, taxMode = 'EXCLUSIVE', charges = 0, billDiscount = 0 } = {}) {
  const mode = gstOn ? String(taxMode || 'EXCLUSIVE').toUpperCase() : 'NONE';
  if (!['INCLUSIVE', 'EXCLUSIVE', 'NONE'].includes(mode)) return { skip: 'tax-mode' };
  const out = [];
  for (const l of Array.isArray(lines) ? lines : []) {
    const qty = exactScaled(l?.qty || 0, 1000);
    if (qty == null || qty < 0) return { skip: 'quantity' };
    if (qty === 0) continue; // a line of nothing adds nothing
    const bp = mode === 'NONE' ? 0 : exactScaled(l?.taxRate || 0, 100);
    if (bp == null || bp < 0 || bp > 10000) return { skip: 'gst-rate' };
    const pack = packPriceOf(l?.rate || 0);
    if (pack?.unsure) return { skip: 'pack-price' };
    const price = pack ? { price: (pack.paise / 100).toFixed(2), price_per: pack.per } : documentPrice(l?.rate || 0);
    if (!price) return { skip: 'price' };
    const pct = typed(l?.disc, 3);
    if (pct === null || Number(pct) > 100) return { skip: 'line-discount' };
    out.push({ qty_milli: qty, ...price, gst_bp: bp, ...(pct ? { discount_pct: pct } : {}) });
  }
  if (!out.length) return { skip: 'empty' };
  const est = { tax_mode: mode, lines: out };
  const c = typed(charges, 11);
  const d = typed(billDiscount, 11);
  if (c === null) return { skip: 'charges' };
  if (d === null) return { skip: 'discount' };
  if (c) est.charges = c;
  if (d) est.bill_discount = d;
  return { est };
}

/**
 * One document through the core, compared with what the page saves.
 * @param doc    { lines, gstOn, taxMode, charges, billDiscount }
 * @param saved  { gst: documentGst(...), total: the grand_total saved }
 */
export function compareEstimate(core, doc, saved) {
  const mapped = toCoreEstimate(doc.lines, doc);
  if (mapped.skip) return { status: 'skipped', reason: mapped.skip };
  const reply = JSON.parse(core.estimate_totals(JSON.stringify(mapped.est)));
  if (reply?.ok !== true) return { status: 'core-error', error: reply?.error || null };
  const e = Object.fromEntries(Object.entries(reply.estimate).map(([k, v]) => [k, Number(v)]));
  const g = saved.gst;
  const web = {
    subtotal: paise(g.subtotal), discount: paise(g.discount), taxable: paise(g.taxable), gst: paise(g.totalTax),
    cgst: paise(g.cgst), sgst: paise(g.sgst), igst: paise(g.igst),
    grand: paise(g.grandTotal), round_off: paise(g.roundOff), total: paise(saved.total),
  };
  const rust = {
    subtotal: e.subtotal, discount: e.discount, taxable: e.taxable, gst: e.gst,
    cgst: g.isInterstate ? 0 : e.half, sgst: g.isInterstate ? 0 : e.half, igst: g.isInterstate ? e.gst : 0,
    grand: e.grand, round_off: e.round_off, total: e.total,
  };
  const fields = Object.keys(web).filter((k) => web[k] !== rust[k]);
  if (!fields.length) return { status: 'same', fields, web, core: rust };
  return { status: 'different', fields, web, core: rust, cls: classOf(fields, web, rust) };
}

/** A paisa here and there, or a whole rupee because the sum sat on 50 paise. */
export function classOf(fields, web, rust) {
  const off = (k) => Math.abs(web[k] - rust[k]);
  if (fields.every((k) => off(k) <= 1)) return 'float-half-paisa';
  const rupee = ['grand', 'round_off', 'total'];
  // A total held at 0 by a large bill discount can be off by less than the rupee.
  if (Math.abs(rust.round_off) === 50 && fields.every((k) => (rupee.includes(k) ? off(k) <= 100 : off(k) <= 1))) return 'float-half-rupee';
  return 'unexplained';
}

/**
 * Fire and forget, when a document is saved (CreateDocument). `where` is
 * 'sales-invoice' for a sales invoice: today its total is worked out by the
 * same rule as a quotation's. (#503 changes that rule; this call goes with it.)
 */
export function shadowEstimate(tenantId, doc, saved, deps = {}, where = 'estimate') {
  try {
    const storage = 'storage' in deps ? deps.storage : browserStorage();
    if (!coreUsable() || !shadowEnabled(tenantId, storage)) return Promise.resolve({ status: 'off' });
    // Copied now: numbers only, no names, no product ids.
    const d = { ...doc, lines: (doc?.lines || []).map((l) => ({ qty: l?.qty, rate: l?.rate, disc: l?.disc, taxRate: l?.taxRate })) };
    const mapped = toCoreEstimate(d.lines, d);
    return runShadow(where, storage, deps, mapped.est || mapped, (core) => compareEstimate(core, d, saved));
  } catch {
    return Promise.resolve({ status: 'failed' });
  }
}
