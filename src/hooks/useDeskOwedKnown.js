import { useEffect, useState } from 'react';
import { useListAnswer } from './useDashboardReads';

/**
 * Desktop: is a figure worked out from these lists known yet?
 *
 * A list with no rows says "none" only when this computer's one-time download
 * has finished (then the copy is the shop's), or when the server has said so
 * since the page opened. Before that an empty list is one that has not come
 * yet, and the sum would be 0, or bills without what was paid on them.
 *
 *   'known' | 'waiting' | 'failed' (no answer, and no copy to go by)
 */

/** Has this computer's one-time download finished? Asked again as lists load. */
export function useWholeCopy(tenantId, loading) {
  const [whole, setWhole] = useState(false);
  useEffect(() => {
    if (!tenantId) return undefined;
    let off = false;
    import('../lib/offline/syncEngine.js').then((m) => m.isBulkSyncDone())
      .then((done) => { if (!off) setWhole(!!done); })
      .catch((err) => console.error('[dashboard] could not tell whether the copy on this computer is whole:', err));
    return () => { off = true; };
  }, [tenantId, loading]);
  return whole;
}

export function useDeskListKnown(table, tenantId, rows, { loading, online, whole }) {
  const answer = useListAnswer(table, tenantId, rows, { loading, online, desktop: true });
  if (rows?.length) return 'known';
  if (loading) return 'waiting';
  if (whole || answer === 'answered') return 'known';
  return answer === 'failed' ? 'failed' : 'waiting';
}

/** "You owe": the four lists it is worked out from. */
export default function useDeskOwedKnown(tenantId, { purchases, suppliers, purchaseReturns, supplierPayments, loading }, { online, whole }) {
  const opts = { loading, online, whole };
  const lists = [
    useDeskListKnown('purchases', tenantId, purchases, opts),
    useDeskListKnown('suppliers', tenantId, suppliers, opts),
    useDeskListKnown('purchase_returns', tenantId, purchaseReturns, opts),
    useDeskListKnown('supplier_payments', tenantId, supplierPayments, opts),
  ];
  if (lists.every((a) => a === 'known')) return 'known';
  return lists.includes('failed') ? 'failed' : 'waiting';
}
