import { useEffect, useMemo, useRef, useState } from 'react';
import { useOffline } from '../context/OfflineContext';
import { todayISOInAppTZ } from '../lib/utils';
import { decoratedSupplierBills } from '../lib/supplierView';
import { waitingPurchases } from '../lib/waitingPurchases';

const NONE = [];

/**
 * The unpaid bills that wait in this computer's queue, for a page that works out what is owed from the server's
 * rows: [{ key: supplier id or null, name, count, due }]. Only to be said beside those figures. Nothing is added
 * to them and nothing is paid from this: the server does not have these bills yet.
 *
 * `purchases`: the page's own list; a bill that is on it is not said again. `refetch`: the page's own, asked once
 * when a waiting one has been sent, so that it is in the figures when it is no longer said here.
 */
export function useWaitingPurchases(tenantId, { purchases, suppliers, refetch }) {
  const { pendingCount, failedCount } = useOffline();   // one refused for good stays in the first count
  const [found, setFound] = useState({ tenantId: null, rows: NONE });
  const last = useRef({ tenantId: null, ids: [] });
  const again = useRef(refetch);
  useEffect(() => { again.current = refetch; });

  useEffect(() => {
    let live = true;
    waitingPurchases(tenantId).then((rows) => {
      if (!live) return;
      const ids = rows.map((r) => r.id);
      const left = last.current.tenantId === tenantId && last.current.ids.some((id) => !ids.includes(id));
      last.current = { tenantId, ids };
      setFound((was) => (!rows.length && !was.rows.length ? was : { tenantId, rows }));
      if (left) again.current?.();
    }).catch((err) => console.error('[purchases] what waits to be sent could not be read:', err));
    return () => { live = false; };
  }, [tenantId, purchases, pendingCount, failedCount]);

  return useMemo(() => {
    if (found.tenantId !== tenantId || !found.rows.length) return NONE;
    const here = new Set((purchases || []).map((p) => p.id));
    const by = new Map();
    const bills = decoratedSupplierBills({ suppliers, purchases: found.rows.filter((r) => !here.has(r.id)), today: todayISOInAppTZ() });
    for (const b of bills) {
      if (!(b.due > 0.005)) continue;
      const name = (suppliers || []).find((s) => s.id === b.supplierKey)?.name || b.supplier_name || 'a supplier';
      const one = by.get(b.supplierKey || name) || { key: b.supplierKey, name, count: 0, due: 0 };
      by.set(b.supplierKey || name, { ...one, count: one.count + 1, due: Math.round((one.due + b.due) * 100) / 100 });
    }
    return [...by.values()];
  }, [found, tenantId, purchases, suppliers]);
}
