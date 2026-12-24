import { useListAnswer } from './useDashboardReads';
import useOnline from './useOnline';

/**
 * Has the server answered for the supplier list AND for the bills? What usePeople
 * and usePurchases hand out first is this device's copy, `loading` already false;
 * an empty copy makes every bill look like one of no listed supplier.
 * 'waiting' | 'answered' | 'failed' (hooks/useDashboardReads useListAnswer).
 */
export default function useSupplierBillsAnswer(tenantId, people, buys) {
  const online = useOnline();
  const list = useListAnswer('suppliers', tenantId, people.suppliers, { loading: people.loading, freshness: people.freshness, online });
  const bills = useListAnswer('purchases', tenantId, buys.purchases, { loading: buys.loading, freshness: buys.freshness, online });
  if (list === 'failed' || bills === 'failed') return 'failed';
  return list === 'answered' && bills === 'answered' ? 'answered' : 'waiting';
}
