/**
 * The Rust core as a silent second opinion on the POS bill (Rust web plan, stage 1).
 * ==========================================================================
 *
 * The POS works its bill out in JavaScript (pages/sales/lib/posTotals). When the
 * switch is on, the same bill also goes through the Rust core (bookledger-core,
 * built to WebAssembly in ./pkg), the two answers are compared paisa for paisa,
 * and any difference is written to console.warn and to a small ring kept in
 * memory and in this browser's localStorage. That is all it does:
 *
 *   - it shows nothing and changes nothing: the caller's figures are never read
 *     back from here, and the caller does not wait for it;
 *   - it makes no network call and touches no server, database, sale queue or
 *     sync code (the .wasm file itself is fetched from the app's own assets,
 *     once, the first time the switch is on);
 *   - any failure inside it (loading, mapping, the core's own error) is caught,
 *     logged once, and the shadow stays quiet after that.
 *
 * THE SWITCH: off for everyone. On only when BOTH
 *   1. the signed-in shop is the demo shop (DEMO_TENANT_ID), and
 *   2. this browser has localStorage['bl.rustShadow'] === '1'
 *      (set it in the browser console; remove it to turn the shadow off).
 *
 * What is compared is what the POS shows: the item total, discount, taxable
 * value, GST and its CGST/SGST halves, the delivery fee and service charge
 * rows, and the bill total (NONE shops: item total, discount, GST 0 and total;
 * the taxable row is not shown there).
 *
 * Stage 2 (Rust web plan): the same check on SAVED bills where they are
 * printed (printShadow.js: the POS slip, the receipt, the invoice), each
 * tagged with WHERE it was seen. Every outcome is counted per place
 * (STATS_KEY): compared, same, different, and skipped with its reason, so a
 * bill the core cannot take is visible instead of silent. A difference is
 * labelled with its cause (CLASSES); the three paisa classes found in stage 1
 * are labelled known. Read it all on /sync-diagnostics/rust-core (demo shop).
 *
 * Real shops (flag.js SHOP_CHECK_ON, off): the POS screen only, COUNTS only
 * (SHOP_STATS_KEY). No ring, no console line about a bill. The core is fetched
 * when the browser is idle and not on a data-saving line. Only the day's
 * counts are sent, once a day (shopCounts.js).
 */

import { DEMO_TENANT_ID, FLAG_KEY, shadowEnabled, shopCheckEnabled, SHOP_CHECK_ON, browserStorage } from './flag';
import { countShopDay, sendShopDays } from './shopCounts';
import { quietImport } from './quietLoad';
import { STATS_KEY, shadowStats, countOutcome } from './counts';

export { DEMO_TENANT_ID, FLAG_KEY, shadowEnabled };
export const RING_KEY = 'bl.rustShadow.diffs';
export const RING_MAX = 50;
export { STATS_KEY, shadowStats, countOutcome };
/** The counts from real shops (flag.js SHOP_CHECK_ON), apart from the demo shop's. */
export const SHOP_STATS_KEY = 'bl.rustShadow.shopStats';

/**
 * Where a bill was compared.
 *   pos-screen  the POS screen while the bill is rung up (stage 1)
 *   pos-edit    the POS screen with a saved bill opened for editing (not in
 *               WHERE: the report adds a place once it has counts)
 *   pos         the slip printed right after a POS sale (CashBillPrint)
 *   receipt     a saved sale's receipt (POSReceipt: sales list, phone print)
 *   invoice     an invoice that follows a saved sale (InvoiceTemplate)
 * A saved return is counted as 'return' (returnShadow.js), a quotation, proforma,
 * challan or Invoice only as 'estimate' (estimateShadow.js), a purchase bill as
 * 'purchase' (purchaseShadow.js); the report adds the row once there is one.
 */
export const WHERE = ['pos-screen', 'pos', 'receipt', 'invoice'];

/**
 * Why a bill came out different. The first three are the stage 1 classes
 * (rust-web-plan/rounding-findings.md), accepted: known. The rest are about
 * how a page prints a saved bill, not about the core; they are shown as not
 * known so somebody looks at them.
 */
export const CLASSES = {
  'float-half-paisa': { known: true, label: 'Half a paisa rounded on a binary number (web shows x.xx5 one paisa down)' },
  'float-half-rupee': { known: false, label: 'A quotation, proforma or challan whose sum is exactly 50 paise: the web rounded a binary number down, one rupee less' },
  'pay-deduction-tie': { known: false, label: 'Pay: the last rupee of an earlier run\'s deduction total is on another deduction, where two had an equal claim; the net pay is the same' },
  'loan-half-rupee': { known: false, label: 'Loan interest or instalment of exactly 50 paise: the web rounded a binary number down, one rupee less' },
  'pay-half-rupee': { known: false, label: 'Pay of exactly 50 paise: the web and the payroll-run function rounded a binary number down, one rupee less' },
  'statement-minus-zero': { known: false, label: 'Statement: a balance of 0 is a hair below 0 on the web, which writes it with a minus sign' },
  'statement-zero-row': { known: false, label: 'Statement: an extra payment row of 0, from a binary number a hair above 0' },
  'statement-day-order': { known: false, label: 'Statement: rows of one day in another order, because some dates carry a time' },
  'supplier-one-paisa': { known: false, label: 'Supplier ledger: exactly one paisa paid at the bill is not credited' },
  'ageing-half-paisa': { known: true, label: 'Ageing: half a paisa, rounded on a binary number (one paisa down)' },
  'ageing-half-paisa-total': { known: true, label: 'Clients list: bills with half a paisa unpaid are added up and rounded once, the core rounds each bill (a paisa or so)' },
  'ageing-one-paisa': { known: false, label: 'Supplier ageing: a bill with exactly one paisa left counts as settled, but a hair above it puts it on the list' },
  'ageing-part-day': { known: false, label: 'Ageing: the page counts whole 24 hours, so a bill dated with a time, or a clock change (none in India), can put it a day off the calendar' },
  'gst-bills-rounded': { known: true, label: 'GSTR-1: each bill is rounded to the paisa, the period\'s total once, so the bills add up to a few paise more or less' },
  'day-deficit-of-nothing': { known: false, label: 'Day Book: a closing of 0 is a hair below 0 on the web, which then calls it a cash deficit' },
  'none-subpaisa-discount': { known: true, label: 'No-GST shop: a discount typed with 3 decimals comes off unrounded' },
  'whole-bill-discount-half-paisa': { known: true, label: 'A discount of the whole bill on goods ending in half a paisa (core: -0.01)' },
  'print-gst-halves': { known: false, label: 'The print halves the GST into CGST and SGST and rounds each half on its own' },
  'print-rate-table-adds-up': { known: true, label: 'The invoice\'s tax-by-rate table is trued up to add up to the GST total; the core rounds each rate on its own' },
  'slip-per-line-rounding': { known: false, label: 'The slip adds up line amounts each rounded to the paisa' },
  'print-ignores-bill-discount': { known: false, label: 'The print works taxable value and GST out before the bill discount, and does not show the discount' },
  'total-not-from-lines': { known: false, label: 'The printed total is the stored bill total; it holds a discount or a charge (delivery fee, service charge) the printed lines do not carry' },
  unexplained: { known: false, label: 'Not explained: look at this one' },
};

const APP_VERSION = (typeof import.meta !== 'undefined' && import.meta.env?.VITE_APP_VERSION) || 'dev';

// ── Mapping the web's bill to the core's integers ───────────────────────────

/**
 * `v` × `scale` (a power of ten) as an exact integer, or null if `v` has more
 * decimals than that. Read off the number's own text, which is what the server
 * is sent and keeps: a typed 0.335 is "0.335", but a worked-out
 * 0.30000000000000004 is not 0.3 there either, so it is refused, not rounded.
 */
export function exactScaled(v, scale) {
  const m = /^(-?\d+)(?:\.(\d+))?$/.exec(String(Number(v)));
  const places = Math.round(Math.log10(scale));
  if (!m || (m[2] || '').length > places) return null;
  const s = Number(m[1] + (m[2] || '').padEnd(places, '0'));
  return Number.isSafeInteger(s) ? s || 0 : null;
}

/**
 * The server reads an order discount as GREATEST(ROUND(discount, 2), 0)
 * (sale_order_discount_shares, till_bill_totals); the core takes that, in paise.
 * Half away from zero on the typed decimal text, so 0.005 is 1 paisa.
 */
export function discountPaise(raw) {
  const n = parseFloat(raw);
  if (!Number.isFinite(n) || n <= 0) return 0;
  const p = Math.round(Number((n * 100).toPrecision(15)));
  return Number.isSafeInteger(p) ? p : null;
}

const MODES = new Set(['INCLUSIVE', 'EXCLUSIVE', 'NONE']);

/**
 * `v` as the plain decimal text the server would store for it (a JS number is
 * sent as its shortest text, and sale_items.rate keeps that exactly), or null
 * if that text is not plain (exponent form) or longer than the core takes.
 */
function plainDecimal(v, maxIntDigits) {
  const n = Number(v);
  if (!Number.isFinite(n) || n < 0) return null;
  const t = String(n);
  const m = /^(\d+)(?:\.(\d{1,18}))?$/.exec(t);
  if (!m || m[1].replace(/^0+/, '').length > maxIntDigits) return null;
  return t;
}

/**
 * A price for the core: { price_e4 }, { price } or null when it cannot take it.
 * Up to 4 decimals go as an integer. Anything longer goes as text, even a hair
 * off a short price (67.94500000000001): the server keeps the price as sent,
 * and that hair decides which way an exact half paisa rounds.
 */
export function corePrice(v) {
  const e4 = /\.\d{5,}|e/.test(String(Number(v ?? 0))) ? null : exactScaled(v ?? 0, 10000);
  if (e4 != null) return e4 < 0 ? null : { price_e4: e4 };
  const text = plainDecimal(v ?? 0, 8);
  return text == null ? null : { price: text };
}

/**
 * The web's POS bill as the core's JSON, or { skip: reason } when the core cannot
 * take it exactly (it is then not compared, and counted as skipped with the reason).
 *
 * Stage 2: a price with more than 4 decimals (a packet price divided by its size)
 * goes as decimal text, exactly as the server stores it; a delivery fee and a
 * service charge go as the core's own fields. Inputs stage 1 took are sent in the
 * same shape as before.
 */
export function toCoreBill(cart, { taxMode = 'EXCLUSIVE', deliveryFee = 0, serviceChargePct = 0, discount = '' } = {}) {
  if (!MODES.has(taxMode)) return { skip: 'tax-mode' };
  const fee = Number(deliveryFee) || 0;
  let feeText = null;
  if (fee !== 0) {
    feeText = plainDecimal(fee, 11);
    if (feeText == null) return { skip: 'delivery-fee' };
  }
  const sc = Number(serviceChargePct) || 0;
  let scBp = 0;
  if (sc !== 0) {
    scBp = exactScaled(sc, 100);
    if (scBp == null || scBp < 0 || scBp > 10000) return { skip: 'service-charge' };
  }
  const lines = Array.isArray(cart) ? cart : [];
  if (!lines.length) return { skip: 'empty' };
  const out = [];
  for (const item of lines) {
    const qty = exactScaled(item?.quantity, 1000);
    const bp = exactScaled(item?.taxRate ?? 0, 100);
    if (qty == null || qty <= 0) return { skip: 'quantity' };
    if (bp == null || bp < 0 || bp > 10000) return { skip: 'gst-rate' };
    const price = corePrice(item?.price);
    if (!price) return { skip: 'price' };
    out.push({ qty_milli: qty, ...price, line_discount_paise: 0, gst_bp: bp });
  }
  const d = discountPaise(discount);
  if (d == null) return { skip: 'discount' };
  const bill = { tax_mode: taxMode, bill_discount_paise: d, lines: out };
  if (feeText != null) bill.delivery_fee = feeText;
  if (scBp) bill.service_charge_bp = scBp;
  return { bill };
}

// ── The two answers, in paise ───────────────────────────────────────────────

/** What the rows show (posTotals totalsRows: Math.round(n * 100) / 100), in paise. */
const rowPaise = (n) => Math.round((Number(n) || 0) * 100) || 0; // || 0: no -0
/** What the big total shows (formatCurrency: two decimals of the double). */
const shownPaise = (n) => Math.round(Number((Number(n) || 0).toFixed(2)) * 100) || 0;

/**
 * The web's figures as the POS displays them, in paise. Uses the same CGST rule
 * as the rows (posTotals splitGst: the first half takes the odd paisa).
 */
export function webFigures(t, taxMode) {
  const gst = rowPaise(t.tax);
  const cgst = Math.ceil(gst / 2);
  const f = {
    subtotal: rowPaise(t.subtotal),
    discount: rowPaise(t.discountAmt),
    gst,
    total: shownPaise(t.total),
  };
  if (taxMode !== 'NONE') Object.assign(f, { taxable: rowPaise(t.taxableAmount), cgst, sgst: gst - cgst });
  // The rows the POS shows only when there is one.
  if (Number(t.deliveryFeeAmt) > 0) f.delivery = rowPaise(t.deliveryFeeAmt);
  if (Number(t.serviceChargeAmt) > 0) f.service = rowPaise(t.serviceChargeAmt);
  return f;
}

/**
 * The core's reply (strings of paise) as the same figures. Besides the stage 1
 * figures: delivery, service, igst (= the GST, for an other-state bill) and,
 * per GST rate, `rate:<bp>:taxable` / `rate:<bp>:gst` (stage 2 core only).
 */
export function coreFigures(reply, taxMode) {
  const c = reply.totals;
  const f = { subtotal: Number(c.subtotal), discount: Number(c.discount), gst: Number(c.gst), total: Number(c.total) };
  if (taxMode !== 'NONE') Object.assign(f, { taxable: Number(c.taxable), cgst: Number(c.cgst), sgst: Number(c.sgst), igst: Number(c.gst) });
  if (c.delivery != null) f.delivery = Number(c.delivery);
  if (c.service != null) f.service = Number(c.service);
  if (taxMode !== 'NONE' && Array.isArray(c.by_rate)) {
    for (const r of c.by_rate) {
      f[`rate:${r.gst_bp}:taxable`] = Number(r.taxable);
      f[`rate:${r.gst_bp}:gst`] = Number(r.gst);
    }
  }
  return f;
}

/** The fields where `shown` (what the page shows) and the core part. */
export function differingFields(shown, core) {
  return Object.keys(shown).filter((k) => shown[k] !== (core[k] ?? 0));
}

/** The core's figures for a mapped bill, or { error }. */
export function coreAnswer(core, bill) {
  const reply = JSON.parse(core.bill_totals(JSON.stringify(bill)));
  if (!reply || reply.ok !== true) return { error: reply?.error || null };
  return { figures: coreFigures(reply, bill.tax_mode) };
}

/**
 * Why `shown` and the core part (one of CLASSES). `bill` is the core input,
 * `typedDiscount` the discount as the page took it (stage 1 class), `where`
 * the place. Re-asks the core with no discount to tell a print that ignores
 * the bill discount from anything else.
 */
export function classify(core, where, bill, typedDiscount, res) {
  const off = res.fields.map((f) => (res.web[f] ?? 0) - (res.core[f] ?? 0));
  const small = off.every((d) => Math.abs(d) <= 1);
  const typed = parseFloat(typedDiscount);
  if (bill.tax_mode === 'NONE' && Number.isFinite(typed) && Math.abs(typed * 100 - Math.round(typed * 100)) > 1e-6) {
    return 'none-subpaisa-discount';
  }
  if (res.core.total < 0 || (res.core.taxable ?? 0) < 0) return 'whole-bill-discount-half-paisa';
  // A printed page that halves the GST and rounds each half (cgst/sgst a paisa
  // off while the GST itself agrees): that is the print's own split. On a bill
  // with another cause too, the other cause names the bill.
  const halves = where !== 'pos-screen'
    ? res.fields.filter((f, i) => (f === 'cgst' || f === 'sgst') && Math.abs(off[i]) <= 1 && !res.fields.includes('gst'))
    : [];
  if (halves.length && halves.length === res.fields.length) return 'print-gst-halves';
  if (halves.length) {
    const rest = res.fields.filter((f) => !halves.includes(f));
    return classify(core, where, bill, typedDiscount, { ...res, fields: rest });
  }
  // An invoice of a discounted bill trues its tax-by-rate table up so the
  // rates add up to the taxable value and the GST it prints
  // (lib/invoiceBillDiscount); the core rounds each rate on its own, which can
  // be a paisa over or under. Only rate rows a paisa off, on a table whose GST
  // adds up to the GST printed.
  if (small && where !== 'pos-screen' && res.fields.every((f) => f.startsWith('rate:'))) {
    const rateGst = (src) => Object.keys(src).filter((k) => /^rate:\d+:gst$/.test(k)).reduce((a, k) => a + (src[k] ?? 0), 0);
    const printedGst = ['cgst', 'sgst', 'igst'].reduce((a, k) => a + (res.web[k] ?? 0), 0);
    if (rateGst(res.web) === printedGst) return 'print-rate-table-adds-up';
  }
  if (small) {
    if (where === 'pos' && res.fields.every((f) => f === 'subtotal')) return 'slip-per-line-rounding';
    return 'float-half-paisa';
  }
  if (where === 'pos' && res.fields.every((f) => f === 'subtotal') && Math.abs(off[0]) <= bill.lines.length) {
    return 'slip-per-line-rounding';
  }
  if (bill.bill_discount_paise > 0) {
    const zero = coreAnswer(core, { ...bill, bill_discount_paise: 0 });
    if (zero.figures) {
      const ok = res.fields.every((f) => {
        if (f === 'total') return false; // the stored total does hold the discount
        if (f === 'discount') return (res.web.discount ?? 0) === 0;
        return Math.abs((res.web[f] ?? 0) - (zero.figures[f] ?? 0)) <= 1;
      });
      if (ok) return 'print-ignores-bill-discount';
    }
  }
  if (where !== 'pos-screen' && res.fields.length === 1 && res.fields[0] === 'total') return 'total-not-from-lines';
  return 'unexplained';
}

/**
 * One bill through the core, compared with the web's own figures.
 * @param core  the loaded module (anything with bill_totals(json) -> json)
 * @returns {{status:'same'|'different'|'skipped'|'core-error', ...}}
 */
export function compareBill(core, cart, opts, webTotals) {
  const taxMode = opts?.taxMode || 'EXCLUSIVE';
  const mapped = toCoreBill(cart, opts);
  if (mapped.skip) return { status: 'skipped', reason: mapped.skip };
  const ans = coreAnswer(core, mapped.bill);
  if (ans.error !== undefined) return { status: 'core-error', error: ans.error, bill: mapped.bill };
  const web = webFigures(webTotals, taxMode);
  const fields = differingFields(web, ans.figures);
  const rust = Object.fromEntries(Object.keys(web).map((k) => [k, ans.figures[k] ?? 0]));
  return { status: fields.length ? 'different' : 'same', fields, web, core: rust, bill: mapped.bill };
}

/**
 * A printed bill against the core. `printed` holds the figures the page prints,
 * in paise (any of subtotal, discount, taxable, gst, cgst, sgst, igst, delivery,
 * service, total, rate:<bp>:taxable, rate:<bp>:gst); only those are compared.
 * `bill` is { taxMode, lines: [{quantity, price, taxRate}], discount,
 * deliveryFee, serviceChargePct } or { skip: reason }.
 */
export function comparePrinted(core, where, bill, printed) {
  if (!bill || bill.skip) return { status: 'skipped', reason: bill?.skip || 'no-bill' };
  const mapped = toCoreBill(bill.lines, bill);
  if (mapped.skip) return { status: 'skipped', reason: mapped.skip };
  const ans = coreAnswer(core, mapped.bill);
  if (ans.error !== undefined) return { status: 'core-error', error: ans.error, bill: mapped.bill };
  const fields = differingFields(printed, ans.figures);
  const rust = Object.fromEntries(Object.keys(printed).map((k) => [k, ans.figures[k] ?? 0]));
  const res = { status: fields.length ? 'different' : 'same', fields, web: printed, core: rust, bill: mapped.bill };
  if (fields.length) res.cls = classify(core, where, mapped.bill, bill.discount, res);
  return res;
}

// ── The record of differences ───────────────────────────────────────────────

let ring = [];

function readRing(storage) {
  try {
    const v = JSON.parse(storage?.getItem(RING_KEY) || '[]');
    return Array.isArray(v) ? v : [];
  } catch {
    return [];
  }
}

/** Adds one entry, keeping the newest RING_MAX in memory and in localStorage. */
export function recordDifference(entry, storage = browserStorage()) {
  const base = ring.length ? ring : readRing(storage);
  ring = [...base, entry].slice(-RING_MAX);
  try {
    storage?.setItem(RING_KEY, JSON.stringify(ring));
  } catch {
    // storage full or blocked: the in-memory ring still has it
  }
  console.warn(`[rust-shadow] the Rust core and the web disagree (${entry.where})`, entry);
}

/** The differences recorded so far (newest last). */
export function shadowDifferences(storage = browserStorage()) {
  return ring.length ? ring.slice() : readRing(storage);
}

// ── The counts: every outcome, per place ────────────────────────────────────

/** Forgets the counts and the differences (the diagnostics page's Clear). */
export function clearShadowRecord(storage = browserStorage()) {
  ring = [];
  try {
    storage?.removeItem(STATS_KEY);
    storage?.removeItem(SHOP_STATS_KEY);
    storage?.removeItem(RING_KEY);
  } catch {
    // nothing else to do
  }
}

// ── Loading the core, once ──────────────────────────────────────────────────

let corePromise = null;
let broken = false;
const loggedOnce = new Set();

function logOnce(kind, err) {
  if (loggedOnce.has(kind)) return;
  loggedOnce.add(kind);
  try {
    console.warn(`[rust-shadow] ${kind}; the shadow check is off for this page`, err);
  } catch {
    // nothing else to do
  }
}

/** False once the core failed to load on this page. */
export const coreUsable = () => !broken;

/** The service worker's cache of the .wasm (pwaCaching.js). */
export const CORE_CACHE = 'rust-core';

/** Starts the core. A kept .wasm that does not start is thrown away, so the next page fetches it again. */
export async function startCore(m) {
  try {
    await m.default();
  } catch (e) {
    // Best effort, not waited for: the failure must be told at once.
    Promise.resolve().then(() => globalThis.caches?.delete(CORE_CACHE)).catch(() => {});
    throw e;
  }
  return m;
}

/** Loads the core once (a separate chunk + .wasm); shared with drive.js. */
export function loadCore() {
  if (!corePromise) {
    // A separate chunk and a separate .wasm asset: nothing of the core is in the
    // main bundle, and nothing is fetched until the switch is on.
    corePromise = quietImport('bookledger_core_wasm', () => import('./pkg/bookledger_core_wasm.js')).then(startCore);
  }
  return corePromise;
}

/** Loads the core for a real shop: when the browser is idle, never on a data-saving line. */
function loadCoreWhenIdle() {
  if (corePromise) return corePromise;
  return new Promise((resolve) => {
    if (typeof requestIdleCallback === 'function') requestIdleCallback(resolve, { timeout: 30000 });
    else setTimeout(resolve, 5000);
  }).then(loadCore);
}

function savesData() {
  return typeof navigator !== 'undefined' && navigator.connection?.saveData === true;
}

const lastKeys = new Map(); // where -> the last bill compared there

/**
 * Fire and forget. Call it after the web's own totals are worked out; it never
 * throws, never rejects and never changes `webTotals`. Returns a promise of what
 * it did (for tests; callers ignore it).
 */
export function shadowBillTotals(tenantId, cart, opts, webTotals, deps = {}) {
  try {
    const storage = 'storage' in deps ? deps.storage : browserStorage();
    if (broken) return Promise.resolve({ status: 'off' });
    const countsOnly = shopCheckEnabled(tenantId, 'shopCheckOn' in deps ? deps.shopCheckOn : SHOP_CHECK_ON);
    if (countsOnly ? savesData() : !shadowEnabled(tenantId, storage)) return Promise.resolve({ status: 'off' });
    if (countsOnly && !(Array.isArray(cart) && cart.length)) return Promise.resolve({ status: 'empty' });
    // Only the numbers: no names, codes or customer details leave the cart.
    const input = {
      taxMode: opts?.taxMode || 'EXCLUSIVE',
      discount: String(opts?.discount ?? ''),
      deliveryFee: Number(opts?.deliveryFee) || 0,
      serviceChargePct: Number(opts?.serviceChargePct) || 0,
      lines: (Array.isArray(cart) ? cart : []).map((i) => ({ quantity: i?.quantity, price: i?.price, taxRate: i?.taxRate })),
    };
    // An edited bill is compared the same way and counted on its own.
    const where = opts?.editing ? 'pos-edit' : 'pos-screen';
    const key = JSON.stringify(input);
    if (lastKeys.get(where) === key) return Promise.resolve({ status: 'unchanged' });
    lastKeys.set(where, key);
    const snapshot = {
      subtotal: webTotals?.subtotal, discountAmt: webTotals?.discountAmt, taxableAmount: webTotals?.taxableAmount,
      tax: webTotals?.tax, total: webTotals?.total,
      deliveryFeeAmt: webTotals?.deliveryFeeAmt, serviceChargeAmt: webTotals?.serviceChargeAmt,
    };
    const shop = runShadow(where, storage, deps, input, (core) => {
      const r = compareBill(core, input.lines, input, snapshot);
      if (r.status === 'different') r.cls = classify(core, 'pos-screen', r.bill, input.discount, r);
      return r;
    }, countsOnly);
    if (!countsOnly) return shop;
    return shop.then((r) => {
      countShopDay(tenantId, { status: r.status, known: !!CLASSES[r.cls]?.known, edited: where === 'pos-edit' }, { storage, ...deps.days });
      // The core has loaded by now, so the browser was idle; not waited for.
      sendShopDays(tenantId, { storage, ...deps.days });
      return r;
    });
  } catch (err) {
    logOnce('the shadow check failed', err);
    return Promise.resolve({ status: 'failed' });
  }
}

/**
 * Loads the core (once), runs `compare(core)`, counts the outcome under `where`
 * and records a difference. Never throws, never rejects. `countsOnly` (a real
 * shop): the count is all that is kept; no bill reaches the ring or the console.
 */
export function runShadow(where, storage, deps, input, compare, countsOnly = false) {
  const load = deps.loadCore || (countsOnly ? loadCoreWhenIdle : loadCore);
  const statsKey = countsOnly ? SHOP_STATS_KEY : STATS_KEY;
  return Promise.resolve()
    .then(load)
    .then(
      (core) => {
        try {
          const r = compare(core);
          countOutcome(where, r.status, { reason: r.reason, cls: r.cls }, storage, statsKey);
          if (countsOnly) return { status: r.status, reason: r.reason, cls: r.cls };
          if (r.status === 'different') {
            recordDifference({
              at: new Date().toISOString(),
              appVersion: APP_VERSION,
              where,
              cls: r.cls || 'unexplained',
              known: !!CLASSES[r.cls]?.known,
              input,
              web: r.web,
              core: r.core,
              fields: r.fields,
            }, storage);
          } else if (r.status === 'core-error') {
            logOnce(`the core refused what it was given (${where})`, r.error);
          }
          return r;
        } catch (err) {
          countOutcome(where, 'failed', {}, storage, statsKey);
          logOnce(`a comparison failed (${where})`, countsOnly ? undefined : err);
          return { status: 'failed' };
        }
      },
      (err) => {
        // Off until the page is opened again. Bills that waited for the same load
        // all end here: one failure, counted once.
        if (broken) return { status: 'off' };
        broken = true;
        countOutcome(where, 'failed', {}, storage, statsKey);
        logOnce('the Rust core did not load', err);
        return { status: 'failed' };
      },
    )
    .catch(() => ({ status: 'failed' }));
}

/**
 * Fire and forget, for a SAVED bill where a page prints it (printShadow.js
 * builds `bill` and `printed`). Same promises as shadowBillTotals: off unless
 * the demo shop and the flag, never throws, never changes what it is given,
 * loads the core only when on.
 */
export function shadowPrintedBill(where, tenantId, bill, printed, deps = {}) {
  try {
    const storage = 'storage' in deps ? deps.storage : browserStorage();
    if (broken || !shadowEnabled(tenantId, storage)) return Promise.resolve({ status: 'off' });
    // Only the numbers: no names, codes or customer details.
    const input = bill?.skip ? { skip: bill.skip } : {
      taxMode: bill?.taxMode || 'EXCLUSIVE',
      discount: String(bill?.discount ?? ''),
      deliveryFee: Number(bill?.deliveryFee) || 0,
      serviceChargePct: Number(bill?.serviceChargePct) || 0,
      lines: (Array.isArray(bill?.lines) ? bill.lines : []).map((i) => ({ quantity: i?.quantity, price: i?.price, taxRate: i?.taxRate })),
    };
    const shown = { ...(printed || {}) };
    const key = JSON.stringify([deps.billId ?? null, input, shown]);
    if (lastKeys.get(where) === key) return Promise.resolve({ status: 'unchanged' });
    lastKeys.set(where, key);
    if (input.skip) {
      // Counted without loading the core: nothing to compare.
      countOutcome(where, 'skipped', { reason: input.skip }, storage);
      return Promise.resolve({ status: 'skipped', reason: input.skip });
    }
    return runShadow(where, storage, deps, input, (core) => comparePrinted(core, where, input, shown));
  } catch (err) {
    logOnce('the shadow check failed', err);
    return Promise.resolve({ status: 'failed' });
  }
}

/** Tests only: forget the loaded core, the ring and what was logged. */
export function __resetShadowForTests() {
  corePromise = null;
  broken = false;
  lastKeys.clear();
  ring = [];
  loggedOnce.clear();
}
