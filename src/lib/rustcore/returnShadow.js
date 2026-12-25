/**
 * The Rust core as a silent second opinion on a RETURN: the refund and its GST
 * that the web works out (lib/returnRefund), against the core's copy of the
 * server's rule (desktop-rs/core/src/returns.rs). Same promises and the same
 * switch as shadow.js: the demo shop and the browser flag only, fire and
 * forget, never throws, shows nothing, changes nothing, calls no server.
 */
import { returnRefund, billIsFlagged } from '../returnRefund';
import {
  shadowEnabled, corePrice, exactScaled, discountPaise, runShadow, coreUsable,
} from './shadow';
import { browserStorage } from './flag';

const pidOf = (it) => it?.productId ?? it?.product_id ?? it?.id ?? null;
const paise = (n) => Math.round((Number(n) || 0) * 100) || 0;

/**
 * A bill and what goes back, as the core's JSON, or { skip: reason }.
 * `earlier`: the lines the bill's standing returns took, [{ id, quantity, rate, taxRate }].
 * The check on a saved return leaves it out, as the web's own refund does. When it is given,
 * also as an empty list, a shop without GST gets the bill's lines too: its last return closes
 * on what was paid for them (20270295).
 */
export function toCoreReturn(sale, lines, taxMode = 'EXCLUSIVE', earlier = null) {
  const mode = String(taxMode || 'EXCLUSIVE').toUpperCase();
  if (!['INCLUSIVE', 'EXCLUSIVE', 'NONE'].includes(mode)) return { skip: 'tax-mode' };
  if (!Array.isArray(lines) || !lines.length) return { skip: 'empty' };
  // Products by number, never by id. A bill line with no product matches nothing.
  const numbers = new Map();
  const numberOf = (pid) => {
    const k = pid ?? Symbol('none');
    if (!numbers.has(k)) numbers.set(k, numbers.size + 1);
    return numbers.get(k);
  };
  const map = (list, pid) => {
    const out = [];
    for (const it of list) {
      // Millionths: the server keeps a returned quantity exactly as sent.
      const qty = exactScaled(it?.quantity, 1e6);
      const bp = exactScaled(it?.taxRate ?? it?.tax_rate ?? 0, 100);
      const price = corePrice(it?.rate ?? it?.price ?? it?.unitPrice);
      if (qty == null || qty <= 0) return { skip: 'quantity' };
      if (bp == null || bp < 0 || bp > 10000) return { skip: 'gst-rate' };
      if (!price) return { skip: 'price' };
      out.push({ product: numberOf(pid(it)), qty_micro: qty, ...price, gst_bp: bp });
    }
    return { out };
  };
  const flagged = billIsFlagged(sale);
  // A shop without GST takes the discount off by value: it needs the bill's lines too.
  const lessDiscount = flagged || (mode === 'NONE' && Number(sale?.discount) > 0);
  const known = earlier && (flagged || mode === 'NONE');
  const bill = lessDiscount || known ? map(Array.isArray(sale?.items) ? sale.items : [], pidOf) : { out: [] };
  if (bill.skip) return bill;
  const back = map(lines, (l) => l?.id ?? null);
  if (back.skip) return back;
  const before = known ? map(earlier, (l) => l?.id ?? null) : { out: [] };
  if (before.skip) return before;
  const d = lessDiscount ? discountPaise(sale?.discount) : 0;
  if (d == null) return { skip: 'discount' };
  return { ret: { tax_mode: mode, after_discount: flagged, bill_discount_paise: d, bill: bill.out, back: back.out,
    ...(before.out.length ? { earlier: before.out } : {}) } };
}

/** One return through the core, compared with the web's own refund. */
export function compareReturn(core, sale, lines, taxMode) {
  const mapped = toCoreReturn(sale, lines, taxMode);
  if (mapped.skip) return { status: 'skipped', reason: mapped.skip };
  const reply = JSON.parse(core.return_totals(JSON.stringify(mapped.ret)));
  if (reply?.ok !== true) return { status: 'core-error', error: reply?.error || null };
  const w = returnRefund(sale, lines, taxMode);
  const web = { total: paise(w.total) };
  const rust = { total: Number(reply.refund.total) };
  // The web names no GST on a bill made before the GST-after-discount rule.
  if (w.flagged) { web.gst = paise(w.gst); rust.gst = Number(reply.refund.gst); }
  const fields = Object.keys(web).filter((k) => web[k] !== rust[k]);
  if (!fields.length) return { status: 'same', fields, web, core: rust };
  const small = fields.every((k) => Math.abs(web[k] - rust[k]) <= 1);
  return { status: 'different', fields, web, core: rust, cls: small ? 'float-half-paisa' : 'unexplained' };
}

/** Fire and forget, when a return is saved (useReturnRefunds). */
export function shadowReturn(tenantId, sale, lines, taxMode, deps = {}) {
  try {
    const storage = 'storage' in deps ? deps.storage : browserStorage();
    if (!coreUsable() || !shadowEnabled(tenantId, storage)) return Promise.resolve({ status: 'off' });
    const nums = (l) => ({ id: pidOf(l), quantity: l?.quantity, rate: l?.rate ?? l?.price ?? l?.unitPrice, taxRate: l?.taxRate ?? l?.tax_rate });
    const bill = {
      gst_after_discount: billIsFlagged(sale),
      discount: sale?.discount,
      items: (Array.isArray(sale?.items) ? sale.items : []).map(nums),
    };
    const back = (Array.isArray(lines) ? lines : []).map(nums);
    // What the record keeps: the core's own input, numbers only, no product ids.
    const input = toCoreReturn(bill, back, taxMode);
    return runShadow('return', storage, deps, input.ret || input, (core) => compareReturn(core, bill, back, taxMode));
  } catch {
    return Promise.resolve({ status: 'failed' });
  }
}
