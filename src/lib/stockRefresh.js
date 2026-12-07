/**
 * After a sale, re-read the stock of just the products it sold -- not the
 * whole catalogue, categories, balances and locations, which is what
 * refetchInventory() did after every sale.
 *
 * Two requests in parallel: the products by id, and their inventory_balances
 * rows (one per location). There is no declared foreign key to embed one in
 * the other, so they cannot be one request without a database change.
 *
 * Server values only: stock is moved by process_sale, never by this screen.
 */

/** @returns {Promise<{ products: object[], balances: object[], ids: string[] }>} throws on a failed read */
export async function readStockFor({ client, tenantId, productIds }) {
  const ids = [...new Set((productIds || []).filter(Boolean))];
  if (!tenantId || !ids.length) return { products: [], balances: [], ids };
  const [pRes, bRes] = await Promise.all([
    client.from('products').select('*').eq('tenant_id', tenantId).in('id', ids),
    client.from('inventory_balances').select('*').eq('tenant_id', tenantId).in('product_id', ids),
  ]);
  if (pRes.error) throw pRes.error;
  if (bRes.error) throw bRes.error;
  const mine = (r) => String(r?.tenant_id) === String(tenantId);   // second lock
  return { products: (pRes.data || []).filter(mine), balances: (bRes.data || []).filter(mine), ids };
}

/** Merge a readStockFor result into the lists on screen. */
export function mergeStock({ products: prevProducts, balances: prevBalances }, { products, balances, ids }, { normProduct = (x) => x, normBalance = (x) => x } = {}) {
  const gone = new Set(products.filter((p) => p.deleted_at).map((p) => p.id));
  const fresh = new Map(products.filter((p) => !p.deleted_at).map((p) => [p.id, normProduct(p)]));
  const nextProducts = prevProducts.filter((p) => !gone.has(p.id)).map((p) => fresh.get(p.id) || p);
  // Balances: every row for these products is replaced by the server's set.
  const idSet = new Set(ids);
  const nextBalances = [...prevBalances.filter((b) => !idSet.has(b.product_id)), ...balances.map(normBalance)];
  return { products: nextProducts, balances: nextBalances, live: products.filter((p) => !p.deleted_at) };
}
