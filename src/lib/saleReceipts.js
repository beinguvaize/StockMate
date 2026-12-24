/**
 * The cash-book rows of these bills: every one, or a throw. Ids go in groups so
 * the request address stays short, and each group is read a page at a time (the
 * server answers 1,000 rows a request). Part of the receipts is never returned:
 * a bill with only some of its receipts would show less paid than it was.
 */
import { fetchAllPages } from './fetchAllPages';
import { inPageOrder } from './pageOrder';

const GROUP = 100;

export async function readSaleReceipts(client, tenantId, saleIds) {
  const out = [];
  for (let i = 0; i < saleIds.length; i += GROUP) {
    const ids = saleIds.slice(i, i + GROUP);
    const { data, error, complete } = await fetchAllPages(() => inPageOrder(client.from('account_transactions')
      .select('id, tenant_id, date, amount, mode, ref_type, ref_id, note')
      .eq('tenant_id', tenantId).eq('ref_type', 'SALE').in('ref_id', ids), 'account_transactions'), { label: 'sale receipts' });
    if (error) throw error;
    if (!complete) throw new Error('too many receipts to read');
    out.push(...data);
  }
  return out;
}
