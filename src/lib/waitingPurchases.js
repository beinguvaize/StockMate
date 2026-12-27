/**
 * The purchases that wait in this computer's queue to be sent, as rows for the Purchases list.
 *
 * The server does not have them, so a list made of its answer alone loses them: after a reload the header said
 * "1 to send" and the purchase was nowhere, and could be entered a second time. This only reads: what is queued,
 * and how and when it is sent, is lib/offline's.
 */
import { billMoney } from '../pages/purchases/lib/saveBill';
import { getRecords } from './offline/cache';
import { outboxEnabled } from './offline/mode';
import { readAllOpsStrict } from './offline/outbox';
import { purchaseTaxColumns } from './purchaseLineTax';

/** The row the server will write, from what is sent to it (process_purchase). supplier: { id, name }, when known. */
export function waitingPurchaseRow(sent, { supplier = null, createdAt }) {
  return {
    id: sent.p_id,
    tenant_id: sent.p_tenant_id,
    linked_product_id: sent.p_product_id,
    quantity: sent.p_quantity,
    total_amount: sent.p_total_amount,
    supplier_id: supplier ? supplier.id || null : sent.p_supplier_id || null,
    supplier_name: supplier?.name || null,
    payment_type: sent.p_payment_type,
    // By process_purchase's own rule: a cash purchase is not due.
    paid_amount: billMoney([{ total_amount: sent.p_total_amount, payment_type: sent.p_payment_type, paid_amount: sent.p_paid_amount }]).paid,
    date: sent.p_date,
    bill_no: sent.p_bill_no || null,
    notes: sent.p_notes || null,
    ...purchaseTaxColumns(sent),
    ...(sent.p_prices_include_gst !== undefined ? { prices_include_gst: sent.p_prices_include_gst } : {}),
    ...(sent.p_round_off ? { round_off: sent.p_round_off } : {}),
    status: 'PENDING',
    created_at: createdAt,
  };
}

/**
 * This shop's waiting purchases, the newest first: the row this device kept when it was queued, or one made from
 * what is to be sent. One that is also waiting to be deleted is left out, and so is one the server has refused
 * for good (FAILED): it does not wait to be sent, the header's "not sent" tells it. Throws when the queue cannot
 * be read: that is not "nothing waits".
 */
export async function waitingPurchases(tenantId) {
  return (await queuedPurchases(tenantId)).waiting;
}

/** The same, with the ones left out there as `refused`: they are still in the queue, and may be sent later. */
export async function queuedPurchases(tenantId) {
  if (!tenantId || !outboxEnabled()) return { waiting: [], refused: [] };
  const ops = (await readAllOpsStrict()).filter((op) => (op.payload?.p_tenant_id || op.payload?.tenant_id || op.tenantId) === tenantId);
  const going = new Set(ops.filter((op) => op.table === 'purchases' && (op.type === 'delete' || op.payload?.deleted_at)).map((op) => op.payload.id));
  const queued = ops.filter((op) => op.table === 'process_purchase' && op.payload?.p_id).reverse();
  if (!queued.length) return { waiting: [], refused: [] };
  const waits = (op) => op.status !== 'FAILED' && !going.has(op.payload.p_id);
  const kept = new Map((await getRecords('purchases')).map((r) => [r.id, r]));
  const rowOf = ({ payload, createdAt }) => {
    const row = kept.get(payload.p_id);
    if (!row) return waitingPurchaseRow(payload, { createdAt });
    return row.bill_no ? row : { ...row, bill_no: payload.p_bill_no || null };   // kept before the row had its number
  };
  return { waiting: queued.filter(waits).map(rowOf), refused: queued.filter((op) => !waits(op)).map(rowOf) };
}
