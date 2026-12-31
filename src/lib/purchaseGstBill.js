/**
 * A purchase bill with GST: what the form shows and what it sends.
 * ==========================================================================
 *
 * The line amount saved on the server is what the supplier is owed, GST
 * included (20270163). The person may type prices before GST or with GST;
 * that choice is made per bill and starts from the shop's tax_mode. Either
 * way each line goes to process_purchase as:
 *
 *   p_total_amount        the line's with-GST total (+ the round off, on one
 *                         line of the bill only)
 *   p_taxable_amount ...  the split, from computePurchaseLineTax
 *   p_prices_include_gst  the bill's choice, so an edit knows how it was typed
 *   p_round_off           only on the line carrying it; |x| <= 1.00 per bill
 *
 * Stock cost is worked out by the server, never sent, by ONE rule: before
 * GST exactly when the line's GST is claimed back (REGULAR shop, supplier
 * with a valid GSTIN: it goes to 1250), else the whole amount paid; never
 * the round off. `stockAmount` mirrors it through purchaseLineStockAmount
 * (glPurchaseLines.js, the same function as the GL split) so the
 * price-change preview shows what the server will store.
 *
 * Against a server without 20270163 (`serverReady` false) the old call is
 * sent unchanged: the typed amount as total_amount, the tax keys only if the
 * tax columns exist, the shop's tax_mode deciding inclusive. Sending the new
 * meaning to an old server would cost stock with GST in it.
 */
import { computePurchaseLineTax, purchaseTaxParams, cleanGstin, isValidGstin, shopStateCode } from './purchaseLineTax';
import { resolveRegistrationType, REG_TYPES } from './gstDocument';
import { stateForCode } from './gstStates';
import { purchaseLineStockAmount } from './glPurchaseLines';

export const ROUND_OFF_LIMIT = 1;

const r2 = (n) => Math.round((Number(n) || 0) * 100) / 100;
const inr = (n) => `₹${r2(n).toLocaleString('en-IN', { minimumFractionDigits: 2, maximumFractionDigits: 2 })}`;

/** GST fields on purchase bills: GST-registered (regular) shops only. */
export const gstFieldsShown = (business) => resolveRegistrationType(business || {}) === REG_TYPES.REGULAR;

/**
 * A bill line as the stock will be costed, for previews only (the cost-change
 * dialog, "last" price, margin warnings, the price check, "keeps N%"): its
 * total_amount becomes what the server will cost the line on
 * (purchase_line_stock_amount, 20270163; round-off never counts). ONE rule:
 * before GST only when the GST is claimed back, else the full amount paid.
 * An older server, or a shop with no GST fields, costs what was typed.
 * @param {object} line  form line: total_amount (as typed), tax_rate
 */
export function previewStockLine(line, { gstOn, serverReady, business, supplierGstin, pricesIncludeGst } = {}) {
  if (!gstOn || !serverReady) return line;
  const t = computePurchaseLineTax({
    amount: parseFloat(line.total_amount) || 0, rate: line.tax_rate, business: business || {},
    supplierGstin, inclusive: !!pricesIncludeGst,
  });
  return t.recorded ? { ...line, total_amount: String(t.stockAmount) } : line;
}

/**
 * A bill with lines that go out exactly as they are saved. Their figures are the saved
 * row's, not worked out again; what the ledger counts of them does not change.
 * @param {object} built             buildPurchaseBill of the OTHER lines, in order
 * @param {Array<object|null>} rows  one per line of the bill: the saved row, or null for a line in `built`
 */
export function withLinesAsSaved(built, rows) {
  let next = 0;
  const lines = rows.map((row) => {
    if (!row) { next += 1; return built.lines[next - 1]; }
    const total = r2(row.total_amount);
    const part = { taxable: r2(row.taxable_amount), cgst: r2(row.cgst_amount), sgst: r2(row.sgst_amount), igst: r2(row.igst_amount) };
    const owed = r2(total - (Number(row.round_off) || 0));
    return {
      asSaved: true, owed, stockAmount: owed, params: { p_total_amount: total },
      tax: { ...part, recorded: true, inclusive: true, interstate: part.igst > 0, tax: r2(part.cgst + part.sgst + part.igst), itcEligible: row.itc_eligible === true },
    };
  });
  const kept = lines.filter((x) => x.asSaved);
  const plus = (key, f) => r2(built[key] + kept.reduce((s, x) => s + f(x), 0));
  return {
    ...built, lines,
    interstate: built.recordedLines ? built.interstate : kept.some((x) => x.tax.igst > 0),
    taxable: plus('taxable', (x) => x.tax.taxable),
    cgst: plus('cgst', (x) => x.tax.cgst), sgst: plus('sgst', (x) => x.tax.sgst), igst: plus('igst', (x) => x.tax.igst),
    tax: plus('tax', (x) => x.tax.tax),
    billTotal: plus('billTotal', (x) => x.params.p_total_amount),
    claimable: plus('claimable', (x) => (x.tax.itcEligible ? x.tax.tax : 0)),
    recordedLines: built.recordedLines + kept.length,
  };
}

/** A bill total for a button: whole rupees, with paise when it has any. */
export function billTotalLabel(n) {
  const v = r2(n);
  const paise = Math.abs(Math.round(v * 100)) % 100 !== 0;
  return `₹${v.toLocaleString('en-IN', paise
    ? { minimumFractionDigits: 2, maximumFractionDigits: 2 }
    : { maximumFractionDigits: 0 })}`;
}

/** The bill's starting choice, from the shop setting. */
export const defaultPricesIncludeGst = (business) =>
  String(business?.tax_mode || '').trim().toUpperCase() === 'INCLUSIVE';

export function basisHint(pricesIncludeGst, { savedNoGst = false } = {}) {
  if (!pricesIncludeGst) return 'As the supplier printed them. GST is added on top.';
  return savedNoGst
    ? 'The saved amounts are the bill total, so GST is taken out of them.'
    : 'The amounts already hold the GST; it is taken out of them.';
}

/** The line under the supplier: GSTIN, state, and which tax applies. */
export function supplierGstinInfo(gstin, business) {
  const g = cleanGstin(gstin);
  if (!isValidGstin(g)) {
    return { valid: false, gstin: null, interstate: false, note: 'No GSTIN saved. GST is recorded, but no credit can be claimed.' };
  }
  const home = shopStateCode(business);
  const code = g.slice(0, 2);
  const interstate = home !== '' && home !== code;
  const state = stateForCode(code) || `State ${code}`;
  return {
    valid: true, gstin: g, interstate, state,
    note: interstate ? `${state}, another state: IGST` : `${state}, same state: CGST + SGST`,
  };
}

/** Feedback while a GSTIN is typed into the quick-add box. */
export function gstinDraftInfo(raw, business) {
  const g = cleanGstin(raw);
  if (!g) return { ok: false, gstin: '', note: '' };
  if (!isValidGstin(g)) return { ok: false, gstin: g, note: '15 characters, as printed on their bill' };
  const i = supplierGstinInfo(g, business);
  return { ok: true, gstin: g, note: `Looks right · ${i.state}, ${i.interstate ? 'another' : 'same'} state` };
}

/** The small text under a line total. */
export function lineCaption(t) {
  if (!t || !t.recorded) return 'not recorded';
  const kind = t.interstate ? 'IGST' : 'GST';
  return t.inclusive ? `incl. ${inr(t.tax)} ${kind}` : `+ ${inr(t.tax)} GST`;
}

/** null when the round off is acceptable, else the message to show. */
export function roundOffError(v) {
  if (v === '' || v === null || v === undefined) return null;
  const n = Number(v);
  if (!Number.isFinite(n)) return 'Round off must be a number';
  if (Math.abs(n) > ROUND_OFF_LIMIT + 1e-9) return 'Round off can be at most ₹1.00 either way';
  return null;
}

/** Does the server have 20270163? From a probe of purchases.prices_include_gst. */
export function serverHasBillGst(error) {
  if (!error) return true;
  const code = String(error.code || '');
  const msg = String(error.message || '');
  if (code === '42703' || code === 'PGRST204' || /prices_include_gst.* does not exist/i.test(msg)) return false;
  return null;
}

/**
 * @param {object} a
 * @param {Array<{amount:number, rate?:number|string|null}>} a.lines  lines to save, empty ones already left out
 * @param {object} a.business
 * @param {string} a.supplierGstin
 * @param {boolean} a.pricesIncludeGst
 * @param {number} [a.roundOff]
 * @param {boolean} [a.serverReady=true]  server has 20270163
 * @param {boolean} [a.taxColumns=true]   server has the tax columns (20261201)
 */
export function buildPurchaseBill({
  lines = [], business = {}, supplierGstin = '', pricesIncludeGst = false, roundOff = 0,
  serverReady = true, taxColumns = true,
} = {}) {
  const showGst = gstFieldsShown(business);
  const ro = serverReady && !roundOffError(roundOff) ? r2(roundOff) : 0;
  const carrier = ro ? lines.reduce((k, l, i) => ((Number(l.amount) || 0) > 0 ? i : k), -1) : -1;
  const gst = supplierGstinInfo(supplierGstin, business);

  const out = lines.map((l, i) => {
    const amount = r2(l.amount);
    if (!serverReady) {
      // The old call, byte for byte.
      const t = computePurchaseLineTax({ amount, rate: showGst ? l.rate : null, business, supplierGstin });
      const params = { p_total_amount: amount, ...(taxColumns === true ? purchaseTaxParams(t) : {}) };
      return { tax: t, owed: amount, stockAmount: amount, params };
    }
    const t = computePurchaseLineTax({
      amount, rate: showGst ? l.rate : null, business, supplierGstin, inclusive: !!pricesIncludeGst,
    });
    const owed = t.recorded ? t.billTotal : amount;
    const lineRo = i === carrier ? ro : 0;
    const params = { p_total_amount: r2(owed + lineRo), ...purchaseTaxParams(t) };
    if (showGst) params.p_prices_include_gst = !!pricesIncludeGst;
    if (lineRo) params.p_round_off = lineRo;
    const stockAmount = purchaseLineStockAmount({
      total_amount: params.p_total_amount, round_off: lineRo,
      prices_include_gst: showGst ? !!pricesIncludeGst : null,
      itc_eligible: t.recorded ? t.itcEligible : null,
      cgst_amount: t.recorded ? t.cgst : null, sgst_amount: t.recorded ? t.sgst : null, igst_amount: t.recorded ? t.igst : null,
    });
    return { tax: t, owed, stockAmount, params };
  });

  const sum = (f) => r2(out.reduce((s, x) => s + (Number(f(x)) || 0), 0));
  const recorded = out.filter((x) => x.tax.recorded);
  const tax = sum((x) => (x.tax.recorded ? x.tax.tax : 0));
  return {
    lines: out,
    showGst,
    interstate: gst.interstate,
    supplier: gst,
    taxable: sum((x) => (x.tax.recorded ? x.tax.taxable : x.owed)),
    cgst: sum((x) => (x.tax.recorded ? x.tax.cgst : 0)),
    sgst: sum((x) => (x.tax.recorded ? x.tax.sgst : 0)),
    igst: sum((x) => (x.tax.recorded ? x.tax.igst : 0)),
    tax,
    roundOff: ro,
    billTotal: r2(sum((x) => x.owed) + ro),
    claimable: sum((x) => (x.tax.recorded && x.tax.itcEligible ? x.tax.tax : 0)),
    recordedLines: recorded.length,
    notRecorded: out.length - recorded.length,
  };
}
