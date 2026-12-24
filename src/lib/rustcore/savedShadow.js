/**
 * The Rust core as a silent second opinion on the other figures the browser
 * works out itself and SAVES:
 *
 *   estimate-edit    a saved quotation, proforma, challan or Invoice only that is
 *                    edited (lib/estimateEdit), against estimate.rs
 *   counter-invoice  the GST invoice the counter writes when the server did not
 *                    (lib/counterInvoice), against the bill rule for a bill with
 *                    GST after the discount and in a shop with no GST, and
 *                    estimate.rs for any other
 *   expense          the GST inside an expense's amount (ExpenseForm), against
 *                    estimate.rs with one line and prices that hold the GST
 *
 * No new rule in the core: these are its bill and document rules. Same promises
 * and the same switch as shadow.js: the demo shop and the browser flag only,
 * fire and forget, never throws, shows nothing, changes nothing, calls no server.
 */
import { shadowEnabled, runShadow, coreUsable, toCoreBill, coreAnswer } from './shadow';
import { browserStorage } from './flag';
import { toCoreEstimate, compareEstimate, paise, classOf } from './estimateShadow';

const outcome = (web, rust, cls) => {
  const fields = Object.keys(web).filter((k) => web[k] !== rust[k]);
  if (!fields.length) return { status: 'same', fields, web, core: rust };
  return { status: 'different', fields, web, core: rust, cls: cls(fields, web, rust) };
};

/** The estimate rule's figures for a mapped document, in paise, or null. */
function documentFigures(core, est) {
  const reply = JSON.parse(core.estimate_totals(JSON.stringify(est)));
  if (reply?.ok !== true) return { error: reply?.error || null };
  return { figures: Object.fromEntries(Object.entries(reply.estimate).map(([k, v]) => [k, Number(v)])) };
}

// ── A saved estimate, edited ────────────────────────────────────────────────

/** The editor's lines and basis as a New document: charges less discount is one signed amount. */
const editedDoc = (lines, basis) => ({
  // Read as calculateGST reads a saved line.
  lines: (Array.isArray(lines) ? lines : []).map((l) => ({
    qty: l?.qty || l?.quantity, rate: l?.rate || l?.sellingPrice, disc: l?.discountPercent, taxRate: l?.taxRate,
  })),
  gstOn: true,
  taxMode: basis?.taxMode,
  charges: Math.max(0, basis?.adjust || 0),
  billDiscount: Math.max(0, -(basis?.adjust || 0)),
});

export const compareEstimateEdit = (core, lines, basis, edit) => compareEstimate(core, editedDoc(lines, basis), edit);

/** Fire and forget, when an edited estimate is saved (EstimateEditor). */
export function shadowEstimateEdit(tenantId, lines, basis, edit, deps = {}) {
  return shadow('estimate-edit', tenantId, deps, () => {
    const d = editedDoc(lines, basis);
    const mapped = toCoreEstimate(d.lines, d);
    return [mapped.est || mapped, (core) => compareEstimate(core, d, edit)];
  });
}

// ── The counter's GST invoice ───────────────────────────────────────────────

/** The bill as the core takes it: { bill } (GST after the discount, or no GST), { est } (any other) or { skip }. */
export function toCoreCounterInvoice(sale, taxMode = 'EXCLUSIVE') {
  const mode = String(taxMode || 'EXCLUSIVE').toUpperCase();
  const items = Array.isArray(sale?.items) ? sale.items : [];
  if (sale?.gstAfterDiscount === true || mode === 'NONE') {
    return toCoreBill(items.map((i) => ({ price: i?.price, quantity: i?.quantity, taxRate: i?.taxRate || 0 })), { taxMode: mode, discount: sale.discount });
  }
  // The invoice reads these prices as holding their GST, whatever the shop's mode.
  return toCoreEstimate(items.map((i) => ({ qty: i?.quantity, rate: i?.price, taxRate: i?.taxRate })), { taxMode: 'INCLUSIVE' });
}

/** What is compared: taxable value, GST and total. The CGST and SGST halves follow from the GST. */
export function compareCounterInvoice(core, sale, taxMode, gst) {
  const mapped = toCoreCounterInvoice(sale, taxMode);
  if (mapped.skip) return { status: 'skipped', reason: mapped.skip };
  const web = { taxable: paise(gst.taxable), gst: paise(gst.totalTax), total: paise(gst.grandTotal), round_off: paise(gst.roundOff) };
  const ans = mapped.bill ? coreAnswer(core, mapped.bill) : documentFigures(core, mapped.est);
  if (!ans.figures) return { status: 'core-error', error: ans.error };
  const f = ans.figures;
  // With no GST the core names no taxable value: it is the total.
  const taxable = f.taxable ?? f.total;
  const rust = mapped.bill
    ? { taxable, gst: f.gst, total: taxable + f.gst, round_off: 0 }
    : { taxable: f.taxable, gst: f.gst, total: f.grand, round_off: f.round_off };
  return outcome(web, rust, (fields) => {
    // The whole bill given away: the core can say -0.01 where the invoice, like the till, says 0.
    if (mapped.bill && rust.total < 0 && web.total === 0) return 'whole-bill-discount-half-paisa';
    // Taxable value and GST each half a paisa off: their sum can be two paise off.
    if (mapped.bill) return fields.every((k) => Math.abs(web[k] - rust[k]) <= (k === 'total' ? 2 : 1)) ? 'float-half-paisa' : 'unexplained';
    return classOf(fields, web, rust);
  });
}

/** Fire and forget, when the sales page writes the invoice itself. */
export function shadowCounterInvoice(tenantId, sale, taxMode, gst, deps = {}) {
  return shadow('counter-invoice', tenantId, deps, () => {
    // Copied now: numbers only, no names, no product ids.
    const s = {
      gstAfterDiscount: sale?.gstAfterDiscount, discount: sale?.discount,
      items: (sale?.items || []).map((i) => ({ price: i?.price, quantity: i?.quantity, taxRate: i?.taxRate })),
    };
    const mapped = toCoreCounterInvoice(s, taxMode);
    return [mapped.bill || mapped.est || mapped, (core) => compareCounterInvoice(core, s, taxMode, gst)];
  });
}

// ── The GST inside an expense ───────────────────────────────────────────────

const toCoreExpense = (e) => toCoreEstimate([{ qty: 1, rate: e?.amount, taxRate: e?.gst_rate }], { taxMode: 'INCLUSIVE' });

/** @param expense  the row as it is saved: { amount, gst_rate, gst_amount } */
export function compareExpense(core, expense) {
  const mapped = toCoreExpense(expense);
  if (mapped.skip) return { status: 'skipped', reason: mapped.skip };
  const ans = documentFigures(core, mapped.est);
  if (!ans.figures) return { status: 'core-error', error: ans.error };
  return outcome({ gst: paise(expense.gst_amount) }, { gst: ans.figures.gst }, classOf);
}

/** Fire and forget, when an expense with GST in it is saved (Expenses page). */
export function shadowExpense(tenantId, expense, deps = {}) {
  if (!(Number(expense?.gst_rate) > 0)) return Promise.resolve({ status: 'off' });
  return shadow('expense', tenantId, deps, () => {
    const e = { amount: expense.amount, gst_rate: expense.gst_rate, gst_amount: expense.gst_amount };
    const mapped = toCoreExpense(e);
    return [mapped.est || mapped, (core) => compareExpense(core, e)];
  });
}

/** The switch, asked before anything else is done. */
function shadow(where, tenantId, deps, prepare) {
  try {
    const storage = 'storage' in deps ? deps.storage : browserStorage();
    if (!coreUsable() || !shadowEnabled(tenantId, storage)) return Promise.resolve({ status: 'off' });
    const [input, compare] = prepare();
    return runShadow(where, storage, deps, input, compare);
  } catch {
    return Promise.resolve({ status: 'failed' });
  }
}
