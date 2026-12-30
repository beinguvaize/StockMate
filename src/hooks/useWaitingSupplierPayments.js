import { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import { useOffline } from '../context/OfflineContext';
import { notOnList, queuedSupplierPayments } from '../lib/waitingSupplierPayments';

const NONE = Object.freeze([]);
/** The queue tells every tab when an entry is added, tried or removed (lib/offline/outbox tellChanged). */
const CHANNEL = 'stockmate-outbox';

/**
 * The shop's supplier payments that wait in this computer's queue (lib/waitingSupplierPayments), kept up to date.
 *
 * One that has left the queue is 'sent': it goes on counting until the server has answered a read of the purchases
 * and of the payments that was asked after that, else its bill would be due again for a moment, or for as long as the
 * list cannot be read.
 *
 *   turns     ref of usePurchases: { last, shown: { purchases, supplier_payments } }, the number of the last read
 *             asked, and of the last one the server answered, for each list
 *   refetch   reads the lists again
 *
 *   waiting   what the page shows
 *   readNow   the same, read from the queue at this moment (before a payment). Throws when it cannot be read
 */
export function useWaitingSupplierPayments(tenantId, { purchases, supplierPayments, turns, refetch }) {
  const { pendingCount, failedCount } = useOffline();
  const [found, setFound] = useState({ tenantId: null, rows: NONE });
  const queued = useRef({ tenantId: null, rows: NONE });
  const left = useRef(new Map());   // payment id -> { row, upTo }
  const latest = useRef({});
  useEffect(() => { latest.current = { tenantId, supplierPayments, refetch }; });

  // Still to be read by the page, after it left the queue.
  const unread = useCallback(() => {
    const { shown } = turns.current;
    const rows = [];
    for (const [id, { row, upTo }] of left.current) {
      const inBills = (shown.purchases || 0) > upTo;
      const inPayments = (shown.supplier_payments || 0) > upTo;
      if (inBills && inPayments) left.current.delete(id);
      else rows.push({ ...row, state: 'sent', reason: null, inBills, inPayments });
    }
    return rows;
  }, [turns]);

  const read = useCallback(async () => {
    const rows = await queuedSupplierPayments(tenantId);
    if (latest.current.tenantId !== tenantId) return rows;
    const now = new Set(rows.map((r) => r.id));
    const gone = queued.current.tenantId === tenantId ? queued.current.rows.filter((r) => !now.has(r.id)) : [];
    for (const row of gone) left.current.set(row.id, { row, upTo: turns.current.last });
    for (const id of now) left.current.delete(id);
    queued.current = { tenantId, rows };
    const all = [...rows, ...unread()];
    setFound((was) => (!all.length && !was.rows.length ? was : { tenantId, rows: all }));
    if (gone.length) Promise.resolve(latest.current.refetch?.()).catch((err) => console.error('[purchases] the list could not be read again after a payment was sent:', err));
    return all;
  }, [tenantId, turns, unread]);

  const readNow = useCallback(async () => notOnList(await read(), latest.current.supplierPayments), [read]);
  const readLogged = useCallback(() => { read().catch((err) => console.error('[purchases] the payments that wait to be sent could not be read:', err)); }, [read]);

  useEffect(() => () => { left.current = new Map(); queued.current = { tenantId: null, rows: NONE }; }, [tenantId]);
  // The counts of the header, and the lists: each new answer may have a payment that had left the queue.
  useEffect(() => { readLogged(); }, [readLogged, pendingCount, failedCount, purchases, supplierPayments]);
  useEffect(() => {
    let changes = null;
    try {
      changes = new BroadcastChannel(CHANNEL);
      changes.onmessage = readLogged;
    } catch (err) {
      console.warn('[purchases] waiting payments follow the header count only:', err?.message || err);
    }
    return () => changes?.close();
  }, [readLogged]);

  const waiting = useMemo(() => {
    const rows = found.tenantId === tenantId ? notOnList(found.rows, supplierPayments) : NONE;
    return rows.length ? rows : NONE;
  }, [found, tenantId, supplierPayments]);
  return { waiting, readNow };
}
