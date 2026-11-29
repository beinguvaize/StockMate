import { classifyWriteFailure } from './writeOutcome';
/**
 * Inventory screen helpers (web redesign, approved inventory-01…16).
 * ==========================================================================
 *
 * Presentation only. Every figure here is read off what the products, the
 * balances and the batches already hold; nothing is written from here and no
 * cost is derived. `costPrice` is the database's weighted average of open
 * batches (recompute_product_cost) and is only ever read.
 *
 * Most of these used to live inline in pages/inventory/index.jsx and its
 * components. They moved here unchanged so they can be tested. "Low" is
 * lib/stockLevels everywhere (owner rule): stock at or below the product's
 * own reorder level, 10 when it has none, in the rows, tiles and chips alike.
 */
import { isRaw, isStocked } from './productTypes';
import { reorderLevel, isLowStock } from './stockLevels';
import { getAppLocale, getAppTimezone } from './utils';

// Postgres numeric arrives as a string: coerce before maths.
export const toNum = (v) => Number(v ?? 0);

/** Reorder level in effect: the product's own, else 10 (lib/stockLevels). */
export const reorderOf = (p = {}) => reorderLevel(p);

/**
 * A row's stock state from its quantity and reorder level (reorderOf):
 * out at 0 or below, low at or below the level, else ok.
 */
export const statusOf = (qty, reorder) => {
  if (qty <= 0) return 'crit';
  return qty <= toNum(reorder) ? 'low' : 'ok';
};

/** Search, type, stock and category filters, exactly as the list applied them. */
export function filterProducts(products = [], { query = '', type = 'ALL', stock = 'ALL', category = '' } = {}) {
  const q = String(query || '').trim().toLowerCase();
  return products.filter((p) => {
    if (q) {
      const hay = `${p.name || ''} ${p.sku || ''} ${p.category || ''} ${p.barcode || ''}`.toLowerCase();
      if (!hay.includes(q)) return false;
    }
    if (type !== 'ALL' && (p.product_type || 'STANDARD').toUpperCase() !== type) return false;
    if (category && (p.category || '') !== category) return false;
    // A service cannot be in, low or out, so it is in none of the answers.
    if (stock !== 'ALL' && !isStocked(p)) return false;
    const stk = toNum(p.stock);
    if (stock === 'IN' && stk <= 0) return false;
    if (stock === 'LOW' && !isLowStock(p, stk)) return false;
    if (stock === 'OUT' && stk !== 0) return false;
    return true;
  });
}

/**
 * The strip's figures. Retail value is over sellable stock only (raw material
 * has no selling price); raw material is its own figure. `inCount` is new for
 * the stock bar: stocked products above their reorder level, so that
 * in + low + out covers every stocked product with stock of 0 or more.
 */
export function inventoryKpis(products = []) {
  const sellable = products.filter((p) => !isRaw(p));
  const raw = products.filter(isRaw);
  const stocked = products.filter(isStocked);
  const val = (list, field) => list.reduce((s, p) => s + (p[field] || 0) * (p.stock || 0), 0);

  const stockValue = val(products, 'costPrice');
  const sellableCost = val(sellable, 'costPrice');
  const retailValue = val(sellable, 'sellingPrice');
  const rawValue = val(raw, 'costPrice');
  const marginValue = retailValue - sellableCost;

  const lowStock = stocked.filter((p) => isLowStock(p, toNum(p.stock))).length;
  const outOfStock = stocked.filter((p) => (p.stock || 0) === 0).length;
  const inCount = stocked.filter((p) => toNum(p.stock) > reorderLevel(p)).length;
  const totalUnits = stocked.reduce((s, p) => s + (p.stock || 0), 0);
  const uniqueCats = new Set(products.map((p) => p.category).filter(Boolean)).size;
  return {
    stockValue, retailValue, rawValue, marginValue, sellableCost,
    rawCount: raw.length, lowStock, outOfStock, inCount, totalUnits, uniqueCats,
  };
}

/** Widths for the in / low / out bar, in percent of the three together. */
export function stockBarParts({ inCount = 0, lowStock = 0, outOfStock = 0 } = {}) {
  const total = inCount + lowStock + outOfStock;
  if (!total) return null;
  const pct = (n) => (n / total) * 100;
  return { in: pct(inCount), low: pct(lowStock), out: pct(outOfStock) };
}

/** "AA" from "Aashirvaad Atta 5 kg": first letters of the first two words. */
export const initials = (name = '') => {
  const words = String(name).trim().split(/\s+/).filter((w) => /[\p{L}\p{N}]/u.test(w));
  if (!words.length) return '?';
  const first = (w) => (w.match(/[\p{L}\p{N}]/u) || ['?'])[0];
  return (first(words[0]) + (words[1] ? first(words[1]) : (words[0].match(/[\p{L}\p{N}]/gu) || [])[1] || '')).toUpperCase();
};

/** One of six soft tints, the same for the same category every time. */
export const avatarTone = (key = '') => {
  let h = 0;
  for (const ch of String(key)) h = (h * 31 + ch.codePointAt(0)) >>> 0;
  return (h % 6) + 1;
};

/**
 * The detail panel's state pill, by the ROW rule (statusOf with the reorder
 * level). Display only.
 */
export function productPill(product, qty, { service = false } = {}) {
  if (service) return { tone: 'neutral', label: 'Service' };
  const st = statusOf(qty, reorderOf(product));
  if (st === 'crit') return { tone: 'bad', label: qty < 0 ? `Below zero · ${qty}` : 'Out of stock' };
  if (st === 'low') return { tone: 'warn', label: `Low · ${qty} left` };
  return { tone: 'good', label: 'In stock' };
}

/**
 * movement_log.type is only ever IN or OUT. Adjustment and Transfer are told
 * apart by the reason text, so classify on that first (unchanged).
 */
export const classifyMovement = (row = {}) => {
  const reason = (row.reason || '').toLowerCase();
  if (/manual|adjust/.test(reason)) return 'ADJUST';
  if (/transfer|godown|to location|relocat/.test(reason)) return 'TRANSFER';
  return (row.type || '').toUpperCase() === 'OUT' ? 'OUT' : 'IN';
};

export const MOVEMENT_LABEL = { IN: 'Stock in', OUT: 'Stock out', ADJUST: 'Adjustment', TRANSFER: 'Transfer' };
export const MOVEMENT_TONE = { IN: 'good', OUT: 'bad', ADJUST: 'warn', TRANSFER: 'info' };

/** Rows of stock history matching a search and a type chip. */
export function filterMovements(log = [], { query = '', type = 'ALL', nameOf = () => '' } = {}) {
  const q = String(query || '').toLowerCase();
  return log.filter((r) => {
    const name = (r.product_name || nameOf(r.product_id) || '').toLowerCase();
    const reason = (r.reason || '').toLowerCase();
    const matchSearch = !q || name.includes(q) || reason.includes(q);
    return matchSearch && (type === 'ALL' || classifyMovement(r) === type);
  });
}

/**
 * "26 Nov", in the shop's time zone. A plain YYYY-MM-DD is taken as that
 * calendar day; a timestamp is shown on the shop's local day.
 */
export function dayMonth(value) {
  if (!value) return '—';
  const s = String(value);
  const ymd = /^\d{4}-\d{2}-\d{2}$/.test(s);
  const d = ymd ? (() => { const [y, m, day] = s.split('-').map(Number); return new Date(Date.UTC(y, m - 1, day)); })() : new Date(s);
  if (Number.isNaN(d.getTime())) return '—';
  return d.toLocaleDateString(getAppLocale(), { day: '2-digit', month: 'short', timeZone: ymd ? 'UTC' : getAppTimezone() });
}

/** Distinct products per price-list tier, and the sum for the tab count. */
export function priceListCounts(priceLists = []) {
  const per = {};
  for (const e of priceLists) {
    (per[e.tier] = per[e.tier] || new Set()).add(e.product_id);
  }
  const out = { total: 0 };
  for (const [tier, set] of Object.entries(per)) { out[tier] = set.size; out.total += set.size; }
  return out;
}

/**
 * Bulk edit, one product: the columns to write. Blank fields are left alone.
 * Moved unchanged from the page: a % change rounds the new price to paise, a
 * fixed price wins over a %, and the reorder level and GST rate are set as
 * typed. Never touches stock or cost.
 */
export function bulkEditPatch(product = {}, patch = {}) {
  const updates = {};
  if (patch.category) updates.category = patch.category;
  if (patch.reorder !== '' && patch.reorder != null) updates.lowStockThreshold = Number(patch.reorder);
  if (patch.pricePct !== '' && patch.pricePct != null) {
    const pct = Number(patch.pricePct) / 100;
    updates.sellingPrice = Math.round(Number(product.sellingPrice || 0) * (1 + pct) * 100) / 100;
  }
  if (patch.sellPrice !== '' && patch.sellPrice != null) updates.sellingPrice = Number(patch.sellPrice);
  if (patch.gstRate !== '' && patch.gstRate != null) updates.taxRate = Number(patch.gstRate);
  return updates;
}

/**
 * GST rates screen (approved gstrates-01…05).
 *
 * ONE STATE FOR "NOT SET" AND "0%". Products are created with taxRate 0, so a
 * product nobody has rated and one the owner chose to keep at 0% are stored
 * identically. The drawing separates them ("Not set" vs "0% exempt"); the data
 * cannot, and inventing a client-side marker would make the web and the phone
 * disagree. So 0, blank and anything unreadable are all "not set" here, and the
 * screen says "Not set or 0%" where it counts them. Separating the two needs a
 * nullable taxRate (blank = not set) on the products table first.
 */
export const GST_PRESET_RATES = [0, 5, 12, 18, 28];
const STRIP_SLABS = [5, 12, 18, 28];

export const hasNoGstRate = (p = {}) => {
  const r = p?.taxRate;
  return r === null || r === undefined || r === '' || !Number.isFinite(Number(r)) || Number(r) === 0;
};

/** The product's rate as a number, or null when it is "not set" (0 / blank). */
export const gstRateOf = (p = {}) => (hasNoGstRate(p) ? null : Number(p.taxRate));

/** A rate typed or picked on the screen: 0-100 with up to 2 decimals, else null. */
export function parseGstRate(raw) {
  if (raw === null || raw === undefined || String(raw).trim() === '') return null;
  const n = Number(raw);
  if (!Number.isFinite(n) || n < 0 || n > 100) return null;
  return Math.round(n * 100) / 100;
}

/** "18%", "0.25%". */
export const gstLabel = (rate) => `${Number(rate).toLocaleString('en-IN', { maximumFractionDigits: 2 })}%`;

const catName = (p) => p?.category || 'Uncategorised';
const byCategoryThenName = (a, b) =>
  catName(a).localeCompare(catName(b)) || String(a.name || '').localeCompare(String(b.name || ''));

/**
 * The rows the table shows. `show` is UNSET (not set or 0%) or ALL. Products in
 * `keep` stay listed whatever the filter, so a row set just now does not vanish
 * from the "Not set" list under the user (gstrates-04). Sorted by category,
 * then name, as drawn.
 */
export function filterGstRows(products = [], { query = '', category = '', show = 'UNSET', keep = null } = {}) {
  const q = String(query || '').trim().toLowerCase();
  return products.filter((p) => {
    if (category && p.category !== category) return false;
    if (q && !`${p.name || ''} ${p.sku || ''} ${p.barcode || ''}`.toLowerCase().includes(q)) return false;
    if (show === 'UNSET' && !hasNoGstRate(p) && !(keep && keep.has(p.id))) return false;
    return true;
  }).sort(byCategoryThenName);
}

export const countNoGstRate = (products = []) => products.filter(hasNoGstRate).length;

/**
 * The strip: how many are not set (or 0%), how many have a rate, and the split
 * of the rated ones by slab. Rates off the four slabs (3%, 0.25%) are "other".
 */
export function gstStrip(products = []) {
  const unset = countNoGstRate(products);
  const mix = STRIP_SLABS.map((rate) => ({ rate, count: 0 }));
  let other = 0;
  products.forEach((p) => {
    const r = gstRateOf(p);
    if (r === null) return;
    const slot = mix.find((m) => m.rate === r);
    if (slot) slot.count += 1; else other += 1;
  });
  return { total: products.length, unset, set: products.length - unset, mix, other };
}

/** How many of `list` fall in each category, most first (dialog chips, result note). */
export function categoryCounts(list = []) {
  const m = new Map();
  list.forEach((p) => m.set(catName(p), (m.get(catName(p)) || 0) + 1));
  return [...m.entries()].map(([category, count]) => ({ category, count }))
    .sort((a, b) => b.count - a.count || a.category.localeCompare(b.category));
}

/* ── Selection ─────────────────────────────────────────────────────────── */

export function toggleTick(selected, id) {
  const n = new Set(selected);
  if (n.has(id)) n.delete(id); else n.add(id);
  return n;
}

/** The header box: 'all' when every shown row is ticked, 'some', or 'none'. */
export function headerTick(selected, rows = []) {
  if (!rows.length) return 'none';
  const on = rows.filter((p) => selected.has(p.id)).length;
  return on === 0 ? 'none' : on === rows.length ? 'all' : 'some';
}

/** Header click: untick the shown rows when all are ticked, otherwise tick them. Others stay as they are. */
export function toggleTickShown(selected, rows = []) {
  const n = new Set(selected);
  if (headerTick(selected, rows) === 'all') rows.forEach((p) => n.delete(p.id));
  else rows.forEach((p) => n.add(p.id));
  return n;
}

/** The ticked products that still exist, in list order. A deleted product drops out. */
export const tickedProducts = (products = [], selected = new Set()) =>
  products.filter((p) => selected.has(p.id)).sort(byCategoryThenName);

/* ── Save ──────────────────────────────────────────────────────────────── */

/**
 * What Apply will write: one product update per ticked product, and the patch
 * is taxRate alone (no stock, cost, price or cess). Null when there is nothing
 * to do or the rate is not a rate.
 */
export function gstSavePlan(ticked = [], rawRate) {
  const rate = parseGstRate(rawRate);
  if (rate === null || !ticked.length) return null;
  return { rate, items: ticked.map((product) => ({ product, patch: { taxRate: rate } })) };
}

/**
 * Run the plan through `write(product, patch)` (the product update path), one
 * product at a time, and sort every outcome:
 *
 *   saved       the server answered yes
 *   queued      desktop only: held in this computer's outbox, sent at sync
 *   rejected    the server answered no: not saved, with its own reason
 *   unconfirmed the connection failed: it MAY have saved, so never "Not saved"
 *
 * useInventory.update answers a transport failure on the web with
 * { error: null, queued: true } although nothing is queued there; that is
 * counted as unconfirmed unless `queuedIsReal` (desktop).
 */
export async function runGstPlan(plan, write, { queuedIsReal = false, shouldStop = null } = {}) {
  const out = { rate: plan?.rate ?? null, saved: [], queued: [], rejected: [], unconfirmed: [], notTried: [], reachedServer: false };
  if (!plan) return out;
  for (const { product, patch } of plan.items) {
    // Stopped (Cancel, or the tab was left): the rest are not written.
    if (shouldStop && shouldStop()) { out.notTried.push(product); continue; }
    let res;
    try {
      res = await write(product, patch);
    } catch (error) {
      res = { error };
    }
    if (res?.error) {
      out.reachedServer = true;
      // PostgREST errors are plain objects; keep their words, and never let a
      // wordless one print as "[object Object]".
      const e = res.error;
      const words = typeof e === 'string' ? e : (e?.message || e?.details || e?.hint || '');
      const f = classifyWriteFailure(words ? { message: String(words) } : '', { noun: 'rate' });
      (f.maySaved ? out.unconfirmed : out.rejected).push({ item: product, error: res.error, reason: f.detail });
    } else if (res?.queued) {
      if (queuedIsReal) out.queued.push(product);
      else {
        out.reachedServer = true;
        out.unconfirmed.push({ item: product, error: null, reason: 'The connection dropped before the server answered.' });
      }
    } else {
      out.reachedServer = true;
      out.saved.push(product);
    }
  }
  return out;
}

/**
 * A whole Set GST rates run: every write with `refresh: false` (the caller's
 * `write` does that), then ONE re-read of the product list at the end, however
 * the run ends: all saved, some refused, stopped part way, or a write that
 * threw. The re-read is skipped only when no write went to the server (every
 * product held in the desktop outbox, or none tried), which is how the desktop
 * path behaved before: it never re-read.
 *
 * A failed re-read never turns a saved product into a failed one: it is
 * reported on its own as `rereadError`.
 */
export async function runGstPlanThenReread(plan, write, reread, opts = {}) {
  let out = { rate: plan?.rate ?? null, saved: [], queued: [], rejected: [], unconfirmed: [], notTried: [], reachedServer: false };
  let crashed = null;
  try {
    out = await runGstPlan(plan, write, opts);
  } catch (err) {
    crashed = err;
    out.reachedServer = true; // unknown: re-read to be safe
  } finally {
    out.rereadError = null;
    if (out.reachedServer && typeof reread === 'function') {
      try {
        const r = await reread();
        if (r?.error) out.rereadError = r.error;
      } catch (err) {
        out.rereadError = err;
      }
    }
  }
  if (crashed) throw crashed;
  return out;
}

/** The re-read failure, in words. */
export const rereadReason = (err) =>
  String((typeof err === 'string' ? err : (err?.message || err?.details || err?.hint)) || 'The server gave no reason.');

/** Ids still to tick after a run: everything that did not certainly save. */
export const stillTicked = (out) => new Set([
  ...(out?.rejected || []).map((f) => f.item.id),
  ...(out?.unconfirmed || []).map((f) => f.item.id),
  ...(out?.notTried || []).map((p) => p.id),
]);

/**
 * The red box's heading. Rejected and unconfirmed are said apart, because only
 * a rejection is known not to have saved.
 */
export function failureHeading(out) {
  const rej = out?.rejected?.length || 0;
  const unc = out?.unconfirmed?.length || 0;
  const skip = out?.notTried?.length || 0;
  const parts = [];
  if (rej) parts.push(`${rej} not saved`);
  if (unc) parts.push(`${unc} not confirmed, may have saved`);
  if (skip) parts.push(`${skip} not tried, stopped`);
  if (!parts.length) return '';
  const all = [...(out.rejected || []), ...(out.unconfirmed || [])].map((f) => f.item).concat(out.notTried || []);
  const tail = all.every(hasNoGstRate) ? 'still ticked, still Not set' : 'still ticked';
  return `${parts.join(' · ')} · ${tail}`;
}

/**
 * Run one write per item, in turn, and keep every failure with its reason.
 * The old loops awaited each write and dropped its error, so a refused
 * delete looked exactly like a done one.
 */
export async function applyEach(items = [], write) {
  const done = [];
  const failed = [];
  for (const item of items) {
    try {
      const res = await write(item);
      if (res?.error) failed.push({ item, error: res.error });
      else done.push(item);
    } catch (error) {
      failed.push({ item, error });
    }
  }
  return { done, failed };
}

/**
 * The Add / Edit form's progress list. Display only: Save still runs the
 * form's own checks (validateItemPricing and the required inputs).
 */
export function formSteps(form = {}, { pricingError = null, hasPhoto = false } = {}) {
  const details = Boolean(String(form.name || '').trim() && String(form.sku || '').trim());
  return [
    { key: 'f1', n: 1, label: 'Details', state: details ? 'done' : 'todo' },
    { key: 'f2', n: 2, label: 'Pricing and units', state: pricingError ? 'todo' : 'done' },
    { key: 'f3', n: 3, label: 'Tax', state: 'done' },
    { key: 'f4', n: 4, label: 'Photo', state: hasPhoto ? 'done' : 'optional' },
  ];
}
