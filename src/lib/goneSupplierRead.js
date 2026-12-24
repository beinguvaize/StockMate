/**
 * For the web Dashboard, which holds neither every purchase nor the suppliers:
 * read only the purchases no listed supplier can hold (no supplier id, or a
 * deleted supplier's), and hand them to the Suppliers page's rule
 * (lib/supplierView goneSupplierBills). Read only; throws when a read fails.
 */
import { fetchAllPages } from './fetchAllPages';
import { normalizeNumericRows } from './numeric';
import { decoratedSupplierBills, goneSupplierBills } from './supplierView';

const all = async (query, label) => {
  const { data, error } = await fetchAllPages(() => query().order('id'), { label });
  if (error) throw new Error(error.message);
  return data;
};

export async function readGoneSupplierBills(client, tenantId, today) {
  const rows = await all(() => client.from('suppliers').select('id, name, deleted_at').eq('tenant_id', tenantId), 'suppliers (ids)');
  const suppliers = rows.filter((s) => !s.deleted_at);
  const removed = rows.filter((s) => s.deleted_at).map((s) => `"${s.id}"`);
  const purchases = await all(() => {
    const q = client.from('purchases').select('*').eq('tenant_id', tenantId).is('deleted_at', null);
    // A bill with neither an id nor a name has no supplier to be missing.
    const typed = 'and(supplier_id.is.null,supplier_name.not.is.null)';
    return q.or(removed.length ? `${typed},supplier_id.in.(${removed.join(',')})` : typed);
  }, 'purchases of no listed supplier');
  return goneSupplierBills(decoratedSupplierBills({ suppliers, purchases: normalizeNumericRows(purchases, ['total_amount', 'paid_amount']), today }), suppliers);
}
