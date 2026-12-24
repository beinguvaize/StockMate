/**
 * A product's stock as the server has it now, by the screen's own rule: the sum
 * of its balance rows, else the figure on the product. "Set to" is sent as a
 * difference, so it is worked out from this, never from a figure on screen.
 * Read only. Throws when it cannot be read.
 */
export async function readStock(client, tenantId, productId) {
  const { data, error } = await client.from('inventory_balances').select('quantity').eq('tenant_id', tenantId).eq('product_id', productId);
  if (error) throw new Error(error.message);
  const sum = (data || []).reduce((s, r) => s + Number(r.quantity), 0);
  if (sum || data?.length) return sum;
  const product = await client.from('products').select('stock').eq('tenant_id', tenantId).eq('id', productId).single();
  if (product.error) throw new Error(product.error.message);
  return Number(product.data?.stock) || 0;
}
