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
 * value, GST and its CGST/SGST halves, and the bill total (NONE shops: item
 * total, discount, GST 0 and total; the taxable row is not shown there). A bill
 * with a delivery fee or a service charge is skipped: the core has neither.
 */

export const DEMO_TENANT_ID = '3d666d92-f5b4-44c3-a811-270557ad2fc6';
export const FLAG_KEY = 'bl.rustShadow';
export const RING_KEY = 'bl.rustShadow.diffs';
export const RING_MAX = 50;

const APP_VERSION = (typeof import.meta !== 'undefined' && import.meta.env?.VITE_APP_VERSION) || 'dev';

function browserStorage() {
  try {
    return typeof localStorage !== 'undefined' ? localStorage : null;
  } catch {
    return null; // storage blocked (private mode, sandboxed frame)
  }
}

/** True only for the demo shop with the browser flag set. Never throws. */
export function shadowEnabled(tenantId, storage = browserStorage()) {
  try {
    if (tenantId !== DEMO_TENANT_ID || !storage) return false;
    return storage.getItem(FLAG_KEY) === '1';
  } catch {
    return false;
  }
}

// ── Mapping the web's bill to the core's integers ───────────────────────────

/** `v` × `scale` as an exact integer, or null if `v` has more decimals than that. */
function exactScaled(v, scale) {
  const n = Number(v);
  if (!Number.isFinite(n)) return null;
  const s = Math.round(n * scale);
  if (!Number.isSafeInteger(s)) return null;
  // A typed 0.335 is 0.33500000000000002 as a double: within a millionth of a
  // step is the same number; further away it has more decimals than the core takes.
  if (Math.abs(n * scale - s) > 1e-6) return null;
  return s;
}

/**
 * The server reads an order discount as GREATEST(ROUND(discount, 2), 0)
 * (sale_order_discount_shares, till_bill_totals); the core takes that, in paise.
 * Half away from zero on the typed decimal text, so 0.005 is 1 paisa.
 */
function discountPaise(raw) {
  const n = parseFloat(raw);
  if (!Number.isFinite(n) || n <= 0) return 0;
  const p = Math.round(Number((n * 100).toPrecision(15)));
  return Number.isSafeInteger(p) ? p : null;
}

const MODES = new Set(['INCLUSIVE', 'EXCLUSIVE', 'NONE']);

/**
 * The web's POS bill as the core's JSON, or { skip: reason } when the core cannot
 * take it exactly (it is then not compared, and not counted as a difference).
 */
export function toCoreBill(cart, { taxMode = 'EXCLUSIVE', deliveryFee = 0, serviceChargePct = 0, discount = '' } = {}) {
  if (!MODES.has(taxMode)) return { skip: 'tax-mode' };
  if ((Number(deliveryFee) || 0) !== 0) return { skip: 'delivery-fee' };
  if ((Number(serviceChargePct) || 0) !== 0) return { skip: 'service-charge' };
  const lines = Array.isArray(cart) ? cart : [];
  if (!lines.length) return { skip: 'empty' };
  const out = [];
  for (const item of lines) {
    const qty = exactScaled(item?.quantity, 1000);
    const price = exactScaled(item?.price ?? 0, 10000);
    const bp = exactScaled(item?.taxRate ?? 0, 100);
    if (qty == null || qty <= 0) return { skip: 'quantity' };
    if (price == null || price < 0) return { skip: 'price' };
    if (bp == null || bp < 0 || bp > 10000) return { skip: 'gst-rate' };
    out.push({ qty_milli: qty, price_e4: price, line_discount_paise: 0, gst_bp: bp });
  }
  const d = discountPaise(discount);
  if (d == null) return { skip: 'discount' };
  return { bill: { tax_mode: taxMode, bill_discount_paise: d, lines: out } };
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
  return f;
}

/** The core's reply (strings of paise) as the same figures. */
export function coreFigures(reply, taxMode) {
  const c = reply.totals;
  const f = { subtotal: Number(c.subtotal), discount: Number(c.discount), gst: Number(c.gst), total: Number(c.total) };
  if (taxMode !== 'NONE') Object.assign(f, { taxable: Number(c.taxable), cgst: Number(c.cgst), sgst: Number(c.sgst) });
  return f;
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
  const reply = JSON.parse(core.bill_totals(JSON.stringify(mapped.bill)));
  if (!reply || reply.ok !== true) return { status: 'core-error', error: reply?.error || null, bill: mapped.bill };
  const web = webFigures(webTotals, taxMode);
  const rust = coreFigures(reply, taxMode);
  const fields = Object.keys(web).filter((k) => web[k] !== rust[k]);
  return { status: fields.length ? 'different' : 'same', fields, web, core: rust, bill: mapped.bill };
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
  console.warn('[rust-shadow] the Rust core and the web disagree on a bill', entry);
}

/** The differences recorded so far (newest last). */
export function shadowDifferences(storage = browserStorage()) {
  return ring.length ? ring.slice() : readRing(storage);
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

function loadCore() {
  if (!corePromise) {
    // A separate chunk and a separate .wasm asset: nothing of the core is in the
    // main bundle, and nothing is fetched until the switch is on.
    corePromise = import('./pkg/bookledger_core_wasm.js').then(async (m) => {
      await m.default();
      return m;
    });
  }
  return corePromise;
}

let lastKey = null;

/**
 * Fire and forget. Call it after the web's own totals are worked out; it never
 * throws, never rejects and never changes `webTotals`. Returns a promise of what
 * it did (for tests; callers ignore it).
 */
export function shadowBillTotals(tenantId, cart, opts, webTotals, deps = {}) {
  try {
    const storage = 'storage' in deps ? deps.storage : browserStorage();
    if (broken || !shadowEnabled(tenantId, storage)) return Promise.resolve({ status: 'off' });
    // Only the numbers: no names, codes or customer details leave the cart.
    const input = {
      taxMode: opts?.taxMode || 'EXCLUSIVE',
      discount: String(opts?.discount ?? ''),
      deliveryFee: Number(opts?.deliveryFee) || 0,
      serviceChargePct: Number(opts?.serviceChargePct) || 0,
      lines: (Array.isArray(cart) ? cart : []).map((i) => ({ quantity: i?.quantity, price: i?.price, taxRate: i?.taxRate })),
    };
    const key = JSON.stringify(input);
    if (key === lastKey) return Promise.resolve({ status: 'unchanged' });
    lastKey = key;
    const snapshot = {
      subtotal: webTotals?.subtotal, discountAmt: webTotals?.discountAmt, taxableAmount: webTotals?.taxableAmount,
      tax: webTotals?.tax, total: webTotals?.total,
    };
    const load = deps.loadCore || loadCore;
    return Promise.resolve()
      .then(load)
      .then(
        (core) => {
          try {
            const r = compareBill(core, input.lines, input, snapshot);
            if (r.status === 'different') {
              recordDifference({
                at: new Date().toISOString(),
                appVersion: APP_VERSION,
                input,
                web: r.web,
                core: r.core,
                fields: r.fields,
              }, storage);
            } else if (r.status === 'core-error') {
              logOnce('the core refused a bill', r.error);
            }
            return r;
          } catch (err) {
            logOnce('a bill could not be compared', err);
            return { status: 'failed' };
          }
        },
        (err) => {
          broken = true;
          logOnce('the Rust core did not load', err);
          return { status: 'failed' };
        },
      )
      .catch(() => ({ status: 'failed' }));
  } catch (err) {
    logOnce('the shadow check failed', err);
    return Promise.resolve({ status: 'failed' });
  }
}

/** Tests only: forget the loaded core, the ring and what was logged. */
export function __resetShadowForTests() {
  corePromise = null;
  broken = false;
  lastKey = null;
  ring = [];
  loggedOnce.clear();
}
