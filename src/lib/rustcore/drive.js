/**
 * Stage 3a (Rust web plan): the Rust core DRIVES the POS screen's sums.
 * ==========================================================================
 *
 * Behind its own switch (flag.js driveEnabled: the demo shop AND this
 * browser's localStorage['bl.rustDrive'] === '1'), the bill pane's rows (items,
 * discount, taxable value, CGST/SGST or IGST) and its total are taken from the
 * Rust core instead of from posTotals. posTotals still works the bill out and
 * is the check:
 *
 *   - core and JS agree to the paisa on every figure, AND the text the screen
 *     would print is the same character for character: the core's figure is
 *     shown ("driven");
 *   - anything else (they differ, the core threw, is still loading or failed
 *     to load, or the bill is of a kind stage 1 never compared): the JS figure
 *     is shown exactly as today ("fell back", with the reason).
 *
 * What it NEVER touches: the `totals` object (posTotals' figures) that the
 * save reads. The payload, the sale queue, the sync engine and every figure
 * that is saved come from posTotals as before; this file only chooses what
 * the bill pane DISPLAYS. The payment step (amount, change, UPI QR, save
 * label) keeps the JS total too: those feed what is paid and saved.
 *
 * The hook that calls this is useCoreDrive.js; this file (and the core) are
 * loaded by it only when the switch is on. Flag off (every real shop): the
 * hook returns the JS rows and total as given and loads nothing.
 */
import { browserStorage } from './flag';
import {
  toCoreBill, coreAnswer, webFigures, differingFields, classify, CLASSES,
  loadCore, recordDifference, shadowStats, STATS_KEY,
} from './shadow';
import { formatCurrency } from '../utils';

export const DRIVE_WHERE = 'pos-drive';

/**
 * Why the JS figure was shown. Stage 1's skips are kept as they were then
 * (delivery fee, service charge and long-decimal prices were not compared in
 * stage 1, so the core does not drive them yet).
 */
export const FALLBACK_REASONS = {
  'core-failed': 'The Rust core did not load in this browser',
  'core-error': 'The core refused the bill',
  differs: 'The core and the web differ on a figure (see the difference list)',
  'shown-text-differs': 'Same paise, but the screen would print it differently (a half paisa total that toFixed and the screen round apart)',
  'row-not-covered': 'The screen shows a row the core does not work out',
  'gst-before-discount': 'The bill uses the old GST-before-discount rule',
  'delivery-fee': 'A delivery fee (not compared in stage 1)',
  'service-charge': 'A service charge (not compared in stage 1)',
  'long-decimal-price': 'A price with more than 4 decimals (packet price / size)',
  'tax-mode': 'An unknown tax mode',
  quantity: 'A quantity the core cannot take exactly',
  'gst-rate': 'A GST rate the core cannot take exactly',
  price: 'A price the core cannot take exactly',
  discount: 'A discount the core cannot take',
  failed: 'Driving failed unexpectedly',
};

/** The screen's row keys, and the core figure each one shows. */
const ROW_FIELD = {
  items: 'subtotal', discount: 'discount', taxable: 'taxable',
  cgst: 'cgst', sgst: 'sgst', igst: 'igst', delivery: 'delivery', service: 'service',
};

const rowPaise = (n) => Math.round((Number(n) || 0) * 100) || 0;
const shownPaise = (n) => Math.round(Number((Number(n) || 0).toFixed(2)) * 100) || 0;

const fallBack = (rows, total, reason, extra = {}) => ({ source: 'js', reason, rows, total, ...extra });

/**
 * Pure. What the bill pane shows for this bill: the core's figures when they
 * agree with the JS ones to the paisa and print the same, else the JS ones.
 * Never throws; never changes `totals` or `rows` (it builds new objects).
 *
 * @param core   the loaded core module (bill_totals), or null when not loaded
 * @param cart   the POS cart (quantity, price, taxRate read)
 * @param opts   { taxMode, deliveryFee, serviceChargePct, discount } as posTotals got them
 * @param totals computePosTotals' result (read only)
 * @param rows   totalsRows(totals, ...) (read only)
 * @returns {{source:'core'|'js', reason?:string, rows:Array, total:number, diff?:object}}
 */
export function driveBill(core, cart, opts, totals, rows) {
  const jsTotal = totals?.total;
  try {
    if (!core) return fallBack(rows, jsTotal, 'core-failed');
    const taxMode = opts?.taxMode || 'EXCLUSIVE';
    if (taxMode !== 'NONE' && totals?.gstAfterDiscount !== true) return fallBack(rows, jsTotal, 'gst-before-discount');
    const mapped = toCoreBill(cart, opts);
    if (mapped.skip) return fallBack(rows, jsTotal, mapped.skip);
    const bill = mapped.bill;
    if (bill.delivery_fee != null) return fallBack(rows, jsTotal, 'delivery-fee');
    if (bill.service_charge_bp) return fallBack(rows, jsTotal, 'service-charge');
    if (bill.lines.some((l) => l.price != null)) return fallBack(rows, jsTotal, 'long-decimal-price');

    const ans = coreAnswer(core, bill);
    if (ans.error !== undefined) return fallBack(rows, jsTotal, 'core-error');
    const cf = ans.figures;

    // 1. The stage 1 comparison: every figure the POS shows, in paise.
    const web = webFigures(totals, taxMode);
    const fields = differingFields(web, cf);
    if (fields.length) {
      const res = { fields, web, core: Object.fromEntries(Object.keys(web).map((k) => [k, cf[k] ?? 0])), bill };
      let cls = 'unexplained';
      try { cls = classify(core, 'pos-screen', bill, opts?.discount, res); } catch { /* keep unexplained */ }
      return fallBack(rows, jsTotal, 'differs', { diff: { ...res, cls } });
    }

    // 2. Each row the screen shows, from the core, checked against the JS row.
    const out = [];
    for (const r of Array.isArray(rows) ? rows : []) {
      const f = ROW_FIELD[r.key];
      if (!f || cf[f] == null) return fallBack(rows, jsTotal, 'row-not-covered');
      if (cf[f] !== rowPaise(r.amount)) return fallBack(rows, jsTotal, 'differs');
      const amount = cf[f] / 100;
      if (formatCurrency(amount) !== formatCurrency(r.amount)) return fallBack(rows, jsTotal, 'shown-text-differs');
      out.push({ ...r, amount });
    }
    // 3. The total, the same way.
    if (cf.total !== shownPaise(jsTotal)) return fallBack(rows, jsTotal, 'differs');
    const total = cf.total / 100;
    if (formatCurrency(total) !== formatCurrency(jsTotal)) return fallBack(rows, jsTotal, 'shown-text-differs');
    return { source: 'core', rows: out, total };
  } catch {
    return fallBack(rows, jsTotal, 'failed');
  }
}

// ── The counts ──────────────────────────────────────────────────────────────

const emptyDrive = () => ({ driven: 0, fellBack: 0, reasons: {} });

/** Counts one driven / fell-back bill under stats.drive (best effort, never throws). */
export function countDrive(result, storage = browserStorage()) {
  try {
    const st = shadowStats(storage);
    if (!st.since) st.since = new Date().toISOString();
    const d = { ...emptyDrive(), ...(st.drive || {}) };
    if (result.source === 'core') d.driven += 1;
    else {
      d.fellBack += 1;
      const k = result.reason || 'unknown';
      d.reasons = { ...d.reasons, [k]: (d.reasons[k] || 0) + 1 };
    }
    st.drive = d;
    storage?.setItem(STATS_KEY, JSON.stringify(st));
  } catch {
    // storage blocked or full
  }
}

const APP_VERSION = (typeof import.meta !== 'undefined' && import.meta.env?.VITE_APP_VERSION) || 'dev';

/** Counts the outcome and, for a difference, records it in the shadow's ring. */
export function noteDrive(result, input, storage = browserStorage()) {
  countDrive(result, storage);
  if (result.diff) {
    try {
      recordDifference({
        at: new Date().toISOString(),
        appVersion: APP_VERSION,
        where: DRIVE_WHERE,
        cls: result.diff.cls || 'unexplained',
        known: !!CLASSES[result.diff.cls]?.known,
        input,
        web: result.diff.web,
        core: result.diff.core,
        fields: result.diff.fields,
      }, storage);
    } catch {
      // best effort
    }
  }
}

/** The core, loaded once and shared with the shadow; rejects if it cannot load. */
export const loadDriveCore = () => loadCore();
