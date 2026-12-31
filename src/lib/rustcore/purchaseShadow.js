/**
 * The Rust core as a silent second opinion on a purchase bill: the GST, the
 * round off, the totals and the amount each line's stock is costed on, as the
 * two purchase forms save them (lib/purchaseGstBill buildPurchaseBill), against
 * the core's copy on whole paise (desktop-rs/core/src/purchase.rs). No unit
 * cost, no profit. Same promises and the same switch as shadow.js: the demo
 * shop and the browser flag only, fire and forget, never throws, shows
 * nothing, changes nothing, calls no server.
 */
import { shadowEnabled, exactScaled, runShadow, coreUsable } from './shadow';
import { browserStorage } from './flag';
import { lineRate } from '../purchaseLineTax';

const paise = (n) => Math.round((Number(n) || 0) * 100) || 0;

/**
 * A form's lines as the core's JSON, or { skip: reason }.
 * @param doc    { lines: [{ total_amount, tax_rate }], gstOn, pricesIncludeGst, roundOff, serverReady }
 * @param built  buildPurchaseBill's answer: which GST applies, and whether it is claimed
 */
export function toCorePurchase(doc, built) {
  if (!doc.serverReady) return { skip: 'old-server' }; // the old call: no totals with GST
  const lines = [];
  for (const l of doc.lines || []) {
    const amount = exactScaled(parseFloat(l?.total_amount) || 0, 100);
    if (amount == null || amount < 0) return { skip: 'amount' };
    const rate = doc.gstOn && built.showGst ? lineRate(l?.tax_rate) : null;
    const bp = rate === null ? null : exactScaled(rate, 100);
    if (rate !== null && bp == null) return { skip: 'gst-rate' };
    lines.push(bp === null ? { amount_paise: amount } : { amount_paise: amount, gst_bp: bp });
  }
  if (!lines.length) return { skip: 'empty' };
  const ro = exactScaled((doc.gstOn && doc.roundOff) || 0, 100);
  if (ro == null || Math.abs(ro) > 100) return { skip: 'round-off' };
  return { bill: {
    prices_include_gst: !!doc.pricesIncludeGst, interstate: built.interstate,
    claimable: built.showGst && built.supplier.valid, round_off_paise: ro, lines,
  } };
}

/** What the form saves, in paise: the bill's figures, and each line's as `line:<n>:<figure>`. */
function webFigures(built) {
  const f = {
    taxable: paise(built.taxable), cgst: paise(built.cgst), sgst: paise(built.sgst), igst: paise(built.igst),
    claimable: paise(built.claimable), round_off: paise(built.roundOff), total: paise(built.billTotal),
  };
  built.lines.forEach((l, i) => Object.entries({
    taxable: l.tax.taxable, cgst: l.tax.cgst, sgst: l.tax.sgst, igst: l.tax.igst,
    round_off: l.params.p_round_off, total: l.params.p_total_amount, stock: l.stockAmount,
  }).forEach(([k, v]) => { f[`line:${i}:${k}`] = paise(v); }));
  return f;
}

/** One bill through the core, compared with what the form saves. */
export function comparePurchase(core, doc, built) {
  const mapped = toCorePurchase(doc, built);
  if (mapped.skip) return { status: 'skipped', reason: mapped.skip };
  const reply = JSON.parse(core.purchase_totals(JSON.stringify(mapped.bill)));
  if (reply?.ok !== true) return { status: 'core-error', error: reply?.error || null };
  const { bill, lines } = reply.purchase;
  const web = webFigures(built);
  const rust = Object.fromEntries(Object.keys(web).map((k) => {
    const [, i, name] = /^line:(\d+):(.+)$/.exec(k) || [];
    return [k, Number(name ? lines[i]?.[name] : bill[k])];
  }));
  const fields = Object.keys(web).filter((k) => web[k] !== rust[k]);
  if (!fields.length) return { status: 'same', fields, web, core: rust };
  return { status: 'different', fields, web, core: rust, cls: classOf(fields, web, rust) };
}

/** Each line at most a paisa off, and the bill by no more than its lines are. */
function classOf(fields, web, rust) {
  const off = (k) => Math.abs(web[k] - rust[k]);
  const lines = fields.filter((k) => k.startsWith('line:'));
  const n = new Set(lines.map((k) => k.split(':')[1])).size;
  return n && fields.every((k) => off(k) <= (k.startsWith('line:') ? 1 : n)) ? 'float-half-paisa' : 'unexplained';
}

/** Fire and forget, when a purchase form saves (MultiPurchaseForm, BillEditForm). */
export function shadowPurchase(tenantId, doc, built, deps = {}) {
  try {
    const storage = 'storage' in deps ? deps.storage : browserStorage();
    if (!coreUsable() || !shadowEnabled(tenantId, storage)) return Promise.resolve({ status: 'off' });
    // Copied now: numbers only, no names, no product ids, no GSTIN.
    const d = { ...doc, lines: (doc?.lines || []).map((l) => ({ total_amount: l?.total_amount, tax_rate: l?.tax_rate })) };
    const mapped = toCorePurchase(d, built);
    return runShadow('purchase', storage, deps, mapped.bill || mapped, (core) => comparePurchase(core, d, built));
  } catch {
    return Promise.resolve({ status: 'failed' });
  }
}
