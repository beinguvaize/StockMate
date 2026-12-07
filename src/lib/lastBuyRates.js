import { fetchAllPages } from './fetchAllPages';

/**
 * Inventory's "last purchase rate": per product, the unit_cost of its newest
 * batch (received_date descending, as Postgres orders it: a batch with no
 * received date sorts first, as it always did here).
 *
 * Every page is read. The order adds `id` after received_date so paging is
 * stable: rows with the same date cannot move between pages.
 *
 * Returns { [product_id]: number }, or null when the read failed (the page
 * then keeps what it had, as before; the failure is logged, not hidden).
 */
export async function readLastBuyRates(client, tenantId) {
  const res = await fetchAllPages(() => client
    .from('product_batches')
    .select('product_id, unit_cost, received_date')
    .eq('tenant_id', tenantId)
    .order('received_date', { ascending: false })
    .order('id'), { label: 'product_batches (last buy)' })
    .catch((error) => ({ data: [], error }));
  if (res.error) {
    console.error('[inventory] last purchase rates failed:', res.error?.message || res.error, res.error);
    return null;
  }
  return lastBuyByProduct(res.data);
}

/** First row per product wins: the rows arrive newest first. */
export function lastBuyByProduct(rows) {
  const m = {};
  (rows || []).forEach((b) => { if (!(b.product_id in m)) m[b.product_id] = Number(b.unit_cost); });
  return m;
}
