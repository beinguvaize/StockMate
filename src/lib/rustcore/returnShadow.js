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
 * @param known  what the form knew of the bill (readReturnBill), or null. The bill's own
 *               GST way counts then, and the core decides itself whether the return closes it.
 *
 * The core TRUSTS `before.paid_paise`: given it, the core would also close an unmarked bill
 * with GST, which the server never does. The server says so by `paid` = null for such a bill
 * (sale_gst_way), and no `before` is sent then. Whoever else calls return_totals must do the same.
 */
export function toCoreReturn(sale, lines, taxMode = 'EXCLUSIVE', known = null) {
  const mode = String(known?.way || taxMode || 'EXCLUSIVE').toUpperCase();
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
  const items = Array.isArray(sale?.items) ? sale.items : [];
  const offNoGst = !flagged && mode === 'NONE' && Number(sale?.discount) > 0;
  // As on the server: a bill with a line that has no product is never known to be all back.
  const settles = known?.paid != null && items.length > 0 && items.every((it) => pidOf(it) != null);
  // Any other bill gives back units x rate: its lines are not needed.
  const bill = flagged || offNoGst || settles ? map(items, pidOf) : { out: [] };
  if (bill.skip) return bill;
  const back = map(lines, (l) => l?.id ?? null);
  if (back.skip) return back;
  const d = flagged || offNoGst ? discountPaise(sale?.discount) : 0;
  if (d == null) return { skip: 'discount' };
  const ret = { tax_mode: mode, after_discount: flagged, bill_discount_paise: d, bill: bill.out, back: back.out };
  if (settles) {
    ret.before = {
      paid_paise: paise(known.paid),
      returned_paise: paise(known.returned),
      // Sums of quantities, so to the nearest millionth.
      back: [...known.back].map(([pid, q]) => [numberOf(items.map(pidOf).find((p) => String(p) === String(pid)) ?? pid), Math.round(q * 1e6)]),
    };
  }
  return { ret };
}

/**
 * One return through the core, compared with the web's own refund.
 * @param known  what the form knew of the bill (readReturnBill), or null
 * @param shown  the refund on the form, in rupees; not given: worked out here
 */
export function compareReturn(core, sale, lines, taxMode, { known = null, shown = null } = {}) {
  const mapped = toCoreReturn(sale, lines, taxMode, known);
  if (mapped.skip) return { status: 'skipped', reason: mapped.skip };
  const reply = JSON.parse(core.return_totals(JSON.stringify(mapped.ret)));
  if (reply?.ok !== true) return { status: 'core-error', error: reply?.error || null };
  const w = returnRefund(sale, lines, taxMode, known);
  const web = { total: paise(shown ?? w.total) };
  const rust = { total: Number(reply.refund.total) };
  // The web names no GST on a bill made before the GST-after-discount rule.
  if (w.flagged) { web.gst = paise(w.gst); rust.gst = Number(reply.refund.gst); }
  const fields = Object.keys(web).filter((k) => web[k] !== rust[k]);
  if (!fields.length) return { status: 'same', fields, web, core: rust };
  const small = fields.every((k) => Math.abs(web[k] - rust[k]) <= 1);
  return { status: 'different', fields, web, core: rust, cls: small ? 'float-half-paisa' : 'unexplained' };
}

/** Fire and forget, when a return is saved (useReturnRefunds). `deps` also holds `known` and `shown` (compareReturn). */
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
    const { known = null, shown = null } = deps;
    const input = toCoreReturn(bill, back, taxMode, known);
    return runShadow('return', storage, deps, input.ret || input, (core) => compareReturn(core, bill, back, taxMode, { known, shown }));
  } catch {
    return Promise.resolve({ status: 'failed' });
  }
}
