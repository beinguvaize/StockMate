/**
 * For the web Dashboard, which holds neither every purchase nor the suppliers:
 * read only the purchases no listed supplier can hold (no supplier id, or a
 * deleted supplier's), and hand them to the Suppliers page's rule
 * (lib/supplierView goneSupplierBills). Read only; throws when a read fails.
 */
import { fetchAllPages } from './fetchAllPages';
import { normalizeNumericRows } from './numeric';
import { decoratedSupplierBills, goneSupplierBills } from './supplierView';

// Removed suppliers go a group at a time, so the request address stays short
// (an id takes about 45 characters of it; all of them in one went past 18,000).
const IDS_A_REQUEST = 100;

const all = async (query, label) => {
  const { data, error, complete } = await fetchAllPages(() => query().order('id'), { label });
  if (error) throw new Error(error.message);
  if (complete === false) throw new Error(`could not read all ${label}`);
  return data;
};

export async function readGoneSupplierBills(client, tenantId, today) {
  const rows = await all(() => client.from('suppliers').select('id, name, deleted_at').eq('tenant_id', tenantId), 'suppliers (ids)');
  const suppliers = rows.filter((s) => !s.deleted_at);
  const removed = rows.filter((s) => s.deleted_at).map((s) => `"${s.id}"`);
  const bills = () => client.from('purchases').select('*').eq('tenant_id', tenantId).is('deleted_at', null);
  // A bill with neither an id nor a name has no supplier to be missing.
  const typed = 'and(supplier_id.is.null,supplier_name.not.is.null)';
  const groups = [];
  for (let i = 0; i < removed.length; i += IDS_A_REQUEST) groups.push(removed.slice(i, i + IDS_A_REQUEST));
  // The typed names go with the first group. A group that fails throws: a
  // notice built from part of the bills would understate what is unpaid.
  const [first = [], ...rest] = groups;
  const purchases = await all(() => bills().or(first.length ? `${typed},supplier_id.in.(${first.join(',')})` : typed),
    'purchases of no listed supplier');
  for (const group of rest) {
    purchases.push(...await all(() => bills().or(`supplier_id.in.(${group.join(',')})`), 'purchases of removed suppliers'));
  }
  // One order, as a single read gave.
  purchases.sort((a, b) => String(a.id).localeCompare(String(b.id)));
  return goneSupplierBills(decoratedSupplierBills({ suppliers, purchases: normalizeNumericRows(purchases, ['total_amount', 'paid_amount']), today }), suppliers);
}
