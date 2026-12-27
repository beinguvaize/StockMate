import { useEffect, useMemo, useRef, useState } from 'react';
import { useOffline } from '../context/OfflineContext';
import { getActiveOwner, opBelongsTo, readAllOpsStrict } from '../lib/offline/outbox';
import { outboxEnabled } from '../lib/offline/mode';
import { invoiceIdForSale, isWaitingInvoice, waitingInvoiceRow } from '../lib/waitingInvoice';

const NONE = { rows: [], refused: new Set() };

/**
 * What this shop's queue says about invoices still to come. The queue is only read; throws when it cannot be.
 *   rows     the invoice the server will write for each queued bill of a named client, the newest first
 *   refused  the ids of those whose bill the server has refused for good (FAILED): they do not wait any more
 */
export async function queuedInvoices(tenantId) {
  if (!tenantId || !outboxEnabled()) return NONE;
  const owner = getActiveOwner();
  const ops = (await readAllOpsStrict()).filter((op) => opBelongsTo(op, owner) && op.payload?.p_tenant_id === tenantId && op.payload.p_id);
  const rows = []; const refused = new Set();
  for (const op of ops.filter((o) => o.table === 'process_sale')) {
    const id = op.payload.p_id;
    if (op.status === 'FAILED') { refused.add(invoiceIdForSale(id)); continue; }
    // Changed on this computer before it was sent (desktop): what is sent last counts.
    const p = ops.filter((o) => o.table === 'edit_sale' && o.payload.p_id === id && o.status !== 'FAILED').at(-1)?.payload || op.payload;
    const row = waitingInvoiceRow({
      saleId: id, tenantId, items: p.p_items || [], totalAmount: p.p_total_amount, date: p.p_date, now: op.createdAt,
      client: p.p_shop_id ? { id: p.p_shop_id } : null,
      paidAmount: p.p_paid_amount ?? (p.p_payment_status === 'PAID' ? p.p_total_amount : 0),
    });
    if (row) rows.unshift(row);
  }
  return { rows, refused };
}

/**
 * The page's invoices with the ones that still wait on this computer. Most are in `invoices` already: New document
 * writes the row beside the queued bill. It cannot when the queue took the bill but the check of it failed, and the
 * till does not; then the bill was in the queue and nowhere on the list. One refused for good is left out.
 * An invoice that is already there, by its own id or its bill's, is never added again.
 */
export function useWaitingInvoices(tenantId, { invoices, clients, refetch }) {
  const { pendingCount, failedCount } = useOffline();   // one refused for good stays in the first count
  const [found, setFound] = useState({ tenantId: null, ...NONE });
  const last = useRef({ tenantId: null, ids: [] });
  const again = useRef(refetch);
  useEffect(() => { again.current = refetch; });

  useEffect(() => {
    let live = true;
    queuedInvoices(tenantId).then((q) => {
      if (!live) return;
      const ids = q.rows.map((r) => r.id);
      // Sent: the server has its invoice now, so the list is read once.
      const sent = last.current.tenantId === tenantId && last.current.ids.some((id) => !ids.includes(id) && !q.refused.has(id));
      last.current = { tenantId, ids };
      setFound((was) => (!ids.length && !q.refused.size && !was.rows.length && !was.refused.size ? was : { tenantId, ...q }));
      if (sent) again.current?.();
    }).catch((err) => console.error('[invoices] what waits to be sent could not be read:', err));
    return () => { live = false; };
  }, [tenantId, invoices, pendingCount, failedCount]);

  return useMemo(() => {
    const list = invoices || [];
    if (found.tenantId !== tenantId || (!found.rows.length && !found.refused.size)) return list;
    const have = new Set(list.flatMap((i) => [i.id, i.sale_id]));
    const more = found.rows.filter((r) => !have.has(r.id) && !have.has(r.sale_id))
      .map((r) => ({ ...r, client_name: (clients || []).find((c) => c.id === r.client_id)?.name || 'Client' }));
    const kept = list.filter((i) => !(isWaitingInvoice(i) && found.refused.has(i.id)));
    return more.length || kept.length < list.length ? [...more, ...kept] : list;
  }, [found, tenantId, invoices, clients]);
}
