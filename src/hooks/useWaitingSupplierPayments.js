import { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import { useOffline } from '../context/OfflineContext';
import { againstLists, onLists, readOwnPayments, supplierPaymentsIn } from '../lib/waitingSupplierPayments';
import { JOURNAL_CHANNEL, changeNote, forgetNote, noteOf, writeNote } from '../lib/supplierPaymentJournal';
import { paymentThere, wholePaymentThere } from '../lib/supplierPaymentLookup';
import { getRecords } from '../lib/offline/cache';
import { takeBackSupplierPayment } from '../lib/takeBackSupplierPayment';

const NONE = Object.freeze([]);
/** The queue tells every tab when an entry is added, tried or removed (lib/offline/outbox tellChanged). */
const CHANNELS = ['stockmate-outbox', JOURNAL_CHANNEL];

/** 'there', 'deleted' (or changed since) or 'absent'; null when the server could not be asked. */
export async function askServerFor(w) {
  if (globalThis.navigator?.onLine === false) return null;
  const { supabase } = await import('../lib/supabase');
  if (w.whole) {
    const is = await wholePaymentThere(supabase, w.id);
    return is === 'missing' ? 'absent' : is;
  }
  const row = await paymentThere(supabase, w.id, w.purchaseId);
  return row && (row.amount ? 'there' : row.used ? 'deleted' : 'absent');
}

/**
 * The shop's supplier payments that this computer made and the lists do not have yet (lib/waitingSupplierPayments),
 * kept up to date. What is known of one is on the device, so another page, another tab and a restart know the same.
 *
 *   turns     ref of usePurchases: { last, shown: { purchases, supplier_payments } }, the number of the last read
 *             asked, and of the last one the server answered, for each list
 *   refetch   reads the lists again
 *
 *   waiting   what the page shows
 *   takeBack  (id) => { ok, why }: lib/takeBackSupplierPayment
 *   readNow   the same, read from the device at this moment (before a payment). Throws when it cannot be read
 */
export function useWaitingSupplierPayments(tenantId, { purchases, supplierPayments, turns, refetch }) {
  const { pendingCount, failedCount } = useOffline();
  const [found, setFound] = useState({ tenantId: null, rows: NONE });
  const left = useRef(new Map());     // payment id -> { row, upTo }: the last read asked when it was seen to have left the queue
  const asking = useRef(new Set());
  const askedOn = useRef(new Map());  // payment id -> the read of the payments after which it was asked for
  const latest = useRef({});
  useEffect(() => { latest.current = { tenantId, purchases, supplierPayments, refetch }; });

  const readAfter = useCallback((id) => {
    const { shown } = turns.current;
    const upTo = left.current.get(id)?.upTo ?? Infinity;
    return { purchases: (shown.purchases || 0) > upTo, payments: (shown.supplier_payments || 0) > upTo };
  }, [turns]);

  const readLists = useCallback(() => {
    Promise.resolve(latest.current.refetch?.()).catch((err) => console.error('[purchases] the lists could not be read again for a payment made here:', err));
  }, []);

  const read = useCallback(async () => {
    const { ops, notes } = await readOwnPayments(tenantId);
    if (latest.current.tenantId !== tenantId) return NONE;
    const rows = supplierPaymentsIn(ops, notes);
    // Queued by a version that did not note it: noted now, so that it is known after it was sent.
    for (const op of ops) {
      if (!notes.some((n) => n.id === op.payload.p_id)) await writeNote(noteOf(op.table, op.payload, { tenantId, queued: true }));
    }
    const here = new Set(rows.map((w) => w.id));
    let gone = false;
    for (const w of rows) {
      if (w.state !== 'sent' && w.state !== 'missing') left.current.delete(w.id);
      else if (!left.current.has(w.id)) { left.current.set(w.id, { row: w, upTo: turns.current.last }); gone = true; }
    }
    // Another tab saw it on its lists and forgot it. This page's lists may be older than that.
    for (const [id, { row }] of left.current) {
      const note = notes.find((n) => n.id === id);
      const after = readAfter(id);
      if (here.has(id)) continue;
      if (note?.dropped || note?.checked?.is === 'deleted' || (after.purchases && after.payments) || onLists(row, latest.current)?.length === 0) left.current.delete(id);
      else rows.unshift(row);
    }
    setFound((was) => (!rows.length && !was.rows.length ? was : { tenantId, rows }));
    if (gone) readLists();
    return rows;
  }, [tenantId, turns, readAfter, readLists]);

  /** Asks the server for those that need it, and forgets the ones this device's own copy has. */
  const settle = useCallback(async (rows) => {
    for (const w of rows) {
      const inQueue = !!w.opId;
      const listed = onLists(w, latest.current);
      if (!inQueue && listed && !listed.length) {
        const copy = { purchases: await getRecords('purchases'), supplierPayments: await getRecords('supplier_payments') };
        if (onLists(w, copy)?.length === 0) await forgetNote(w.id);
        continue;
      }
      // Sent: the lists are asked first. Read after it, and it is not there: changed or deleted since, or never sent.
      const onRead = turns.current.shown.supplier_payments;
      const ask = inQueue ? w.check : w.state === 'sent' && !listed && readAfter(w.id).payments && askedOn.current.get(w.id) !== onRead;
      if (!ask || asking.current.has(w.id)) continue;
      asking.current.add(w.id);
      try {
        const is = await askServerFor(w);
        if (!is) continue;
        if (!inQueue) askedOn.current.set(w.id, onRead);
        await changeNote(w.id, { checked: { is, of: inQueue ? w.tried : 'left' } });
        // Recorded, or changed since: the lists here do not have that yet. Refused for the first time: another device
        // may have paid. Not at each later try: that would read the lists at every sync.
        if (inQueue && (is !== 'absent' || w.before !== 'absent')) readLists();
      } finally { asking.current.delete(w.id); }
    }
  }, [readAfter, readLists, turns]);

  const readLogged = useCallback(async () => {
    try { await settle(await read()); } catch (err) { console.error('[purchases] the payments that wait to be sent could not be read:', err); }
  }, [read, settle]);
  const takeBack = useCallback(async (id) => {
    try {
      const res = await takeBackSupplierPayment(tenantId, id, askServerFor);
      readLists();
      return res;
    } catch (err) {
      console.error('[purchases] a supplier payment could not be taken back:', err);
      return { ok: false, why: err?.message || String(err) };
    }
  }, [tenantId, readLists]);
  const readNow = useCallback(async () => againstLists(await read(), latest.current, readAfter), [read, readAfter]);

  useEffect(() => () => { left.current = new Map(); }, [tenantId]);
  // The counts of the header, and the lists: each new answer may have a payment that had left the queue.
  useEffect(() => { readLogged(); }, [readLogged, pendingCount, failedCount, purchases, supplierPayments]);
  useEffect(() => {
    const open = [];
    try {
      for (const name of CHANNELS) {
        const channel = new BroadcastChannel(name);
        channel.onmessage = readLogged;
        open.push(channel);
      }
    } catch (err) {
      console.warn('[purchases] waiting payments follow the header count only:', err?.message || err);
    }
    // One was sent and the lists could not be read then: they can be now.
    const online = () => { if (left.current.size) readLists(); readLogged(); };
    window.addEventListener?.('online', online);
    return () => { open.forEach((c) => c.close()); window.removeEventListener?.('online', online); };
  }, [readLogged, readLists]);

  const waiting = useMemo(() => {
    const rows = found.tenantId === tenantId ? againstLists(found.rows, { purchases, supplierPayments }, readAfter) : NONE;
    return rows.length ? rows : NONE;
  }, [found, tenantId, purchases, supplierPayments, readAfter]);
  return { waiting, readNow, takeBack };
}
