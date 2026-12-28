import { useEffect, useMemo, useState } from 'react';
import { useOffline } from '../context/OfflineContext';
import { useLeftQueue } from './useLeftQueue';
import { todayISOInAppTZ } from '../lib/utils';
import { decoratedSupplierBills } from '../lib/supplierView';
import { queuedPurchases } from '../lib/waitingPurchases';

const NONE = [];

/**
 * The unpaid bills that wait in this computer's queue, for a page that works out what is owed from the server's
 * rows: [{ key: supplier id or null, name, count, due, state }]. Only to be said beside those figures. Nothing is
 * added to them and nothing is paid from this: the server does not have these bills yet.
 *
 * state   undefined: waits to be sent. 'sent': it has left the queue, and the page's list does not have it yet.
 *         'unread': the same, and the list could not be brought up to date (hooks/useLeftQueue).
 *
 * `purchases`: the page's own list; a bill that is on it is not said again. `refetch`: the page's own, asked when
 * a waiting one has been sent, until the list has it.
 */
export function useWaitingPurchases(tenantId, { purchases, suppliers, refetch }) {
  const { pendingCount, failedCount } = useOffline();   // one refused for good stays in the first count
  const [found, setFound] = useState({ tenantId: null, rows: NONE });
  const shown = useMemo(() => new Set((purchases || []).map((p) => p.id)), [purchases]);
  const { left, tell } = useLeftQueue(tenantId, { shown, refetch });

  useEffect(() => {
    let live = true;
    queuedPurchases(tenantId).then(({ waiting, refused }) => {
      if (!live) return;
      setFound((was) => (!waiting.length && !was.rows.length ? was : { tenantId, rows: waiting }));
      tell(waiting, refused);
    }).catch((err) => console.error('[purchases] what waits to be sent could not be read:', err));
    return () => { live = false; };
  }, [tenantId, purchases, pendingCount, failedCount, tell]);

  return useMemo(() => {
    const say = (rows, state) => {
      const by = new Map();
      const bills = decoratedSupplierBills({ suppliers, purchases: rows.filter((r) => !shown.has(r.id)), today: todayISOInAppTZ() });
      for (const b of bills) {
        if (!(b.due > 0.005)) continue;
        const name = (suppliers || []).find((s) => s.id === b.supplierKey)?.name || b.supplier_name || 'a supplier';
        const one = by.get(b.supplierKey || name) || { key: b.supplierKey, name, count: 0, due: 0, ...(state ? { state } : {}) };
        by.set(b.supplierKey || name, { ...one, count: one.count + 1, due: Math.round((one.due + b.due) * 100) / 100 });
      }
      return [...by.values()];
    };
    const waiting = found.tenantId === tenantId ? found.rows : NONE;
    if (!waiting.length && !left.length) return NONE;
    return [
      ...say(waiting),
      ...say(left.filter((x) => !x.failed && !x.refused).map((x) => x.row), 'sent'),
      ...say(left.filter((x) => x.failed).map((x) => x.row), 'unread'),
    ];
  }, [found, left, tenantId, shown, suppliers]);
}
