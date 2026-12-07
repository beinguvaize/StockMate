/**
 * The GST on one purchase line, worked out once, here.
 * ==========================================================================
 *
 * The purchase form shows these figures and sends them to process_purchase,
 * which stores them on the line. The GST reports read what was stored
 * (gstReporting.purchaseTax), never this function, so a later change here
 * cannot rewrite a return already filed.
 *
 * What it decides:
 *   intra-state  supplier and shop in the same state: CGST + SGST, half each
 *   inter-state  different states: IGST
 *                (a state that is not known on either side counts as the same
 *                state, the rule calculateGST already uses)
 *   inclusive    the amount typed already holds the GST, so it is taken out
 *   exclusive    the amount typed is before GST, so the GST sits on top
 *   ITC          claimable only by a REGULAR shop, on a bill from a supplier
 *                whose GSTIN is on record. A composition or unregistered shop,
 *                or a supplier with no GSTIN, records the tax but no credit.
 *
 * What it never does: change the amount. `amount` is the line total the
 * person typed, and it is saved as purchases.total_amount exactly as before,
 * so the stock cost (total_amount / quantity, in process_purchase) is
 * untouched. In EXCLUSIVE mode the GST on top is reported as `taxOnTop` for
 * the form to show; it is not added to what the supplier is owed.
 *
 * No rate means no tax: `rate` null or blank returns recorded:false and the
 * line is saved with no tax fields, exactly as today.
 */
import { computeLineTax } from './taxLine';
import { resolveRegistrationType, REG_TYPES } from './gstDocument';
import { stateCodeFor } from './gstStates';

const GSTIN_RE = /^[0-9]{2}[A-Z]{5}[0-9]{4}[A-Z]{1}[0-9A-Z]{1}Z[0-9A-Z]{1}$/;

export const cleanGstin = (g) => String(g || '').trim().toUpperCase().replace(/\s/g, '');
export const isValidGstin = (g) => GSTIN_RE.test(cleanGstin(g));

const r2 = (n) => Math.round((Number(n) || 0) * 100) / 100;

/** The shop's two-digit state code, from whatever the profile carries. */
export function shopStateCode(business = {}) {
  const b = business || {};
  const explicit = String(b.state_code || '').trim();
  if (/^\d{2}$/.test(explicit)) return explicit;
  const g = cleanGstin(b.gst_no || b.gstin);
  if (/^\d{2}/.test(g)) return g.slice(0, 2);
  return stateCodeFor(b.state || '') || '';
}

/** A rate the line carries, or null. 0 is a real rate; blank is not. */
export function lineRate(raw) {
  if (raw === undefined || raw === null || raw === '') return null;
  const n = Number(raw);
  return Number.isFinite(n) && n >= 0 && n <= 100 ? n : null;
}

/**
 * @param {object} args
 * @param {number} args.amount         line total as typed (saved as total_amount)
 * @param {number|string|null} args.rate  GST % for the line, or null
 * @param {object} args.business       business_profile row (tax_mode, gst_no,
 *                                     state / state_code, gst_registration_type)
 * @param {string} args.supplierGstin  the supplier's GSTIN, '' if none on record
 * @returns {{
 *   recorded: boolean, inclusive: boolean, interstate: boolean,
 *   taxRate: number|null, taxable: number, cgst: number, sgst: number,
 *   igst: number, tax: number, taxOnTop: number, billTotal: number,
 *   itcEligible: boolean, supplierGstin: string|null, placeOfSupply: string|null,
 *   stockAmount: number
 * }}
 */
export function computePurchaseLineTax({ amount = 0, rate = null, business = {}, supplierGstin = '', inclusive: basis } = {}) {
  const amt = Number(amount) || 0;
  const taxRate = lineRate(rate);
  const mode = String(business?.tax_mode || 'EXCLUSIVE').trim().toUpperCase();
  // `inclusive` given: the bill's own "Prices on the bill are" choice.
  // Not given (older callers): the shop's tax_mode. NONE: the shop does not
  // split tax on its own bills, so whatever it typed is the final figure.
  const inclusive = typeof basis === 'boolean' ? basis : mode !== 'EXCLUSIVE';
  const gstin = cleanGstin(supplierGstin);
  const supplierRegistered = isValidGstin(gstin);
  const home = shopStateCode(business);
  const supplierState = supplierRegistered ? gstin.slice(0, 2) : '';
  const interstate = home !== '' && supplierState !== '' && home !== supplierState;
  const regType = resolveRegistrationType(business);
  const itcEligible = regType === REG_TYPES.REGULAR && supplierRegistered;

  const base = {
    inclusive, interstate, taxRate,
    supplierGstin: supplierRegistered ? gstin : null,
    placeOfSupply: home || null,
    itcEligible,
  };

  if (taxRate === null) {
    return {
      ...base, recorded: false, taxable: r2(amt), cgst: 0, sgst: 0, igst: 0,
      tax: 0, taxOnTop: 0, billTotal: r2(amt), itcEligible: false, stockAmount: r2(amt),
    };
  }

  const L = computeLineTax({ qty: 1, rate: amt, taxRate, interstate, inclusive });
  const taxable = r2(L.taxable);
  let cgst = r2(L.cgst), sgst = r2(L.sgst);
  const igst = r2(L.igst);
  // Round the two halves so they add to the rounded whole: an odd paisa goes
  // to SGST rather than vanishing.
  if (!interstate) {
    const whole = r2(L.tax);
    cgst = r2(whole / 2);
    sgst = r2(whole - cgst);
  }
  const tax = r2(cgst + sgst + igst);
  // Inclusive: taxable + tax should be the amount; any rounding paisa is
  // absorbed by taxable so the three always add back to what was typed.
  const taxableOut = inclusive ? r2(amt - tax) : taxable;
  const billTotal = inclusive ? r2(amt) : r2(taxableOut + tax);
  return {
    ...base, recorded: true, taxable: taxableOut, cgst, sgst, igst, tax,
    taxOnTop: inclusive ? 0 : tax,
    billTotal,
    // What the server costs this line's stock on once saved with "Prices on
    // the bill are" (purchase_line_stock_amount, 20270163; no round-off): ONE
    // rule, before GST exactly when the GST is claimed back (it goes to 1250),
    // else what is paid.
    stockAmount: itcEligible && billTotal > 0 ? r2(billTotal - tax) : billTotal,
  };
}

/**
 * The process_purchase parameters for a line's tax. Empty when no rate was
 * given, so the call is byte-for-byte what it was before this existed.
 */
export function purchaseTaxParams(t) {
  if (!t || !t.recorded) return {};
  return {
    p_taxable_amount: t.taxable,
    p_tax_rate: t.taxRate,
    p_cgst_amount: t.cgst,
    p_sgst_amount: t.sgst,
    p_igst_amount: t.igst,
    p_itc_eligible: t.itcEligible,
    p_supplier_gstin: t.supplierGstin,
    p_place_of_supply: t.placeOfSupply,
  };
}

/**
 * Does this database store purchase tax? Answered from a probe of the
 * tax_rate column: true when it exists, false when PostgREST or Postgres
 * says it does not (production until 20261201 is applied), null when the
 * probe could not tell (offline, timeout). Only `true` turns the tax fields
 * on, so an unknown answer behaves exactly as today.
 */
export function taxColumnsFromProbe(error) {
  if (!error) return true;
  const code = String(error.code || '');
  const msg = String(error.message || '');
  if (code === '42703' || code === 'PGRST204' || /column .*tax_rate.* does not exist/i.test(msg)) return false;
  return null;
}

/**
 * The columns process_purchase writes for these parameters, for the row the
 * offline cache shows until the server copy arrives.
 */
export function purchaseTaxColumns(params = {}) {
  if (!params || params.p_tax_rate === undefined) return {};
  return {
    taxable_amount: params.p_taxable_amount, tax_rate: params.p_tax_rate,
    cgst_amount: params.p_cgst_amount, sgst_amount: params.p_sgst_amount, igst_amount: params.p_igst_amount,
    itc_eligible: params.p_itc_eligible, supplier_gstin: params.p_supplier_gstin, place_of_supply: params.p_place_of_supply,
  };
}

/**
 * The same tax as edit_purchase_bill's per-line jsonb keys. Empty for a line
 * with no rate, which leaves the saved tax untouched on the server.
 */
export function lineTaxKeys(params = {}) {
  const c = purchaseTaxColumns(params);
  return Object.keys(c).length ? c : {};
}

/**
 * A product's GST rate for prefilling, or null. Only `taxRate`, the column a
 * sale snapshots. `tax_rate` defaults to 18 in the database, so reading it
 * would prefill a rate nobody chose.
 */
export const productRate = (product) => lineRate(product?.taxRate);

/**
 * The gate usePurchases applies before a save. Only a definite yes from the
 * column probe sends tax: against a database without 20261201 (or before the
 * probe answers) process_purchase is called with exactly the old argument
 * list, because PostgREST matches a function by its named parameters and a
 * call carrying p_tax_rate etc. would find no function and fail.
 */
export function gatedPurchaseTaxParams(taxColumns, taxParams) {
  return taxColumns === true ? (taxParams || {}) : {};
}

/** The same gate for one edit_purchase_bill line. */
export function gatedLineTaxKeys(taxColumns, taxParams) {
  return taxColumns === true ? lineTaxKeys(taxParams) : {};
}
