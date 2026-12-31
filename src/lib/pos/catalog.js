/**
 * Resolving a scan, without reading the catalogue to do it.
 * ==========================================================================
 *
 * What this replaces, at InvoiceBuilder.jsx:425-442:
 *
 *   products.find(p => p.barcode && p.barcode.toLowerCase() === q.toLowerCase())
 *   products.find(p => p.sku     && p.sku.toLowerCase()     === q.toLowerCase())
 *
 * Two linear passes over the whole catalogue, each lowercasing BOTH sides on
 * every candidate, run once per scan. At 151 products nobody notices. At
 * 50,000 it is 100,000 string allocations between the beep and the line
 * appearing, on a counter PC, while the next customer waits.
 *
 * The fix is not a faster loop, it is not looping: build the lookup once when
 * the catalogue changes and then answer each scan with a Map hit.
 *
 * WHY THIS IS A PURE FUNCTION OVER AN ARRAY AND NOT A DATABASE CALL
 *
 * The local IndexedDB catalogue (offline/db.js) has exactly these indexes and
 * will serve this once the rollout reaches a tenant. But the array is already
 * in memory on every surface, today, for every tenant — so building a Map from
 * it costs one pass per catalogue change and fixes the scan for everyone
 * immediately, rollout or not. The two are the same shape on purpose: moving a
 * caller to the database later is changing where `resolve` reads from, not
 * what it means.
 *
 * It also fixes a real miss, not only a slow one. See BARCODE FORMS below.
 */

import { barcodeKeys, skuNorm } from '../offline/normalise.js';
import { isValidEan13 } from '../labelPrint';

/**
 * Build the lookup for one catalogue.
 *
 * BARCODE FORMS. A product entered with a 13-digit EAN does not match the
 * 12-digit UPC-A its label actually carries; they differ by one leading zero.
 * The old exact-string compare therefore reported "not in the catalog" for an
 * item sitting on the shelf, which to a cashier is indistinguishable from the
 * catalogue truncation that was fixed separately. Every form a product answers
 * to is indexed, via the same normalise.js rules the local database uses, so
 * the two cannot disagree about what a scan means.
 *
 * EVERY PRODUCT on a code is kept. Nothing stops two products carrying one
 * barcode, and the list's order changes with each sync, so "the first" would
 * be a different product from one customer to the next. The phone has the same
 * rules (mobile_app/lib/core/utils/barcode.dart): change them together.
 */
export function buildCatalogIndex(products = []) {
  const byBarcode = new Map();
  const bySku = new Map();
  const byId = new Map();
  const duplicateCodes = new Set();
  const put = (map, key, p) => { const at = map.get(key); if (at) at.push(p); else map.set(key, [p]); };

  for (const p of products) {
    if (!p?.id) continue;
    byId.set(p.id, p);

    for (const key of barcodeKeys(p.barcode)) {
      if (byBarcode.has(key)) duplicateCodes.add(key);
      put(byBarcode, key, p);
    }

    const sku = skuNorm(p.sku);
    if (sku) put(bySku, sku, p);
  }

  return { byBarcode, bySku, byId, duplicateCodes, size: products.length };
}

/**
 * Which products a scanned (or typed) code means: none, one, or several. With
 * several the caller asks; it never picks.
 *
 * Barcode before SKU, because that is the order of frequency at a counter and
 * because a scanner emits a barcode.
 */
export function findByCode(index, code) {
  if (!index || !code) return [];
  const onBarcode = new Set(barcodeKeys(code).flatMap((key) => index.byBarcode.get(key) || []));
  if (onBarcode.size) return [...onBarcode];
  const onSku = index.bySku.get(skuNorm(code));
  if (onSku) return onSku;
  // Labels printed before labelPrint's 12-digit rule: a product with 12 digits
  // was printed as an EAN-13, whose 13th digit is only a check digit. Last, so
  // a product that carries the scanned code itself always comes first.
  const text = String(code).trim();
  if (!isValidEan13(text)) return [];
  const head = text.slice(0, 12);
  return (index.byBarcode.get(head) || []).filter((p) => skuNorm(p.barcode) === head);
}

/**
 * The weighing-scale PLU, matched against barcode OR sku.
 *
 * Shops put the PLU in whichever field they already use, which is why this
 * looks in both. Separate from findByCode because the code it is given is NOT
 * what was scanned: it is the item part extracted from a scale label, and
 * keeping the two apart stops a future change to one quietly altering the
 * other.
 */
export function findByPlu(index, itemCode) {
  if (!index || !itemCode) return [];
  const code = skuNorm(String(itemCode));
  return index.byBarcode.get(code) || index.bySku.get(code) || [];
}

const only = (hits) => (hits.length === 1 ? hits[0] : null);

/** The one product a code means; null when there is none, or more than one. */
export const resolveScan = (index, code) => only(findByCode(index, code));
export const resolvePlu = (index, itemCode) => only(findByPlu(index, itemCode));
