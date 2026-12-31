import { useEffect, useState } from 'react';
import { useListAnswer } from './useDashboardReads';

/**
 * Desktop: can "You owe" be worked out from the four lists it has?
 *
 * A list with no rows says "none" only when this computer's one-time download
 * has finished (then the copy is the shop's), or when the server has said so
 * since the page opened. Before that an empty list is one that has not come
 * yet, and the sum would be 0, or bills without what was paid on them.
 *
 *   'known' | 'waiting' | 'failed' (no answer, and no copy to go by)
 */
export default function useDeskOwedKnown(tenantId, { purchases, suppliers, purchaseReturns, supplierPayments, loading }, online) {
  const [whole, setWhole] = useState(false);
  useEffect(() => {
    if (!tenantId) return undefined;
    let off = false;
    import('../lib/offline/syncEngine.js').then((m) => m.isBulkSyncDone())
      .then((done) => { if (!off) setWhole(!!done); })
      .catch((err) => console.error('[dashboard] could not tell whether the copy on this computer is whole:', err));
    return () => { off = true; };
  }, [tenantId, loading]);

  const opts = { loading, online, desktop: true };
  const lists = [
    [purchases, useListAnswer('purchases', tenantId, purchases, opts)],
    [suppliers, useListAnswer('suppliers', tenantId, suppliers, opts)],
    [purchaseReturns, useListAnswer('purchase_returns', tenantId, purchaseReturns, opts)],
    [supplierPayments, useListAnswer('supplier_payments', tenantId, supplierPayments, opts)],
  ].filter(([rows]) => !rows?.length).map(([, answer]) => answer);
  if (!lists.length) return 'known';
  if (loading) return 'waiting';
  if (whole || lists.every((a) => a === 'answered')) return 'known';
  return lists.includes('failed') ? 'failed' : 'waiting';
}
