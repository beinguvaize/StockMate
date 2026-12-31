/**
 * Which bills behind the Day Book's cash rows are voided, for its "Voided"
 * label only. A row collected today can belong to a bill raised (and voided)
 * on an earlier day, which the day's own sales read does not hold. Nothing
 * read here feeds a total.
 *
 * Read straight from the server, never through the offline cache: caching
 * these few columns would replace the cached bill with them.
 */
import { VOIDED_BILL_FILTER } from './dayBook';

const PER_READ = 100; // keeps the request address short

/** Bill ids the day's cash-book rows name that the day's sales do not. */
export function billIdsToCheck(saleReceipts = [], sales = []) {
  const have = new Set((sales || []).map((s) => String(s.id)));
  const ids = (saleReceipts || []).map((r) => String(r.ref_id ?? '')).filter((id) => id && !have.has(id));
  return [...new Set(ids)];
}

/** The voided ones among `ids`, or null when the read failed. */
export async function readVoidedBillIds(client, tenantId, ids = []) {
  const found = [];
  try {
    for (let i = 0; i < ids.length; i += PER_READ) {
      const { data, error } = await client
        .from('sales').select('id, tenant_id, paymentStatus')
        .eq('tenant_id', tenantId).or(VOIDED_BILL_FILTER)
        .in('id', ids.slice(i, i + PER_READ));
      if (error) throw error;
      found.push(...(data || []).map((s) => String(s.id)));
    }
  } catch (err) {
    console.warn('[daybook] could not check for voided bills:', err?.message || err);
    return null;
  }
  return found;
}
