import { classifyError } from './errorCodes';
import { mayHaveCommitted } from './serverReach';

/**
 * Van load / unload: move each line from one location to another.
 *
 * Preferred path: transfer_inventory_atomic, one transaction per product that
 * locks the source row and refuses (TRANSFER_SHORT) instead of clamping at 0.
 *
 * Fallback: a database without transfer_inventory_atomic (PostgREST answers
 * PGRST202 before running anything) gets the calls the web made before
 * Nov 2026: adjust_inventory_atomic out, adjust_inventory_atomic in, and a
 * compensating add back if the second one fails. Same behaviour as today's
 * live app, so a preview pointed at an older database is no worse.
 *
 * Errors keep the 'Deduct error (<id>): ...' / 'Add error (<id>): ...' shape
 * that vehiclesView.transferOutcome reads per line.
 *
 * rpc: (name, params) => Promise<{ error }>
 * reasons: { out, in, rollback } for the fallback's movement_log rows.
 */
export const isMissingRpcFunction = (error) =>
  !!error && (error.code === 'PGRST202' || error.code === '42883'
    || /could not find the function/i.test(String(error.message || '')));

/** Why a line did not move. A busy server (a deadlock among them) refused it whole: said in plain words, with the support code. */
const why = (error) => (classifyError(error).code === 'SRV-02' && !mayHaveCommitted(error)
  ? 'The server was busy, so this did not move. Try again. (SRV-02)' : error.message);

async function legacyMove(rpc, { productId, quantity, fromLocId, toLocId, tenantId, reasons }) {
  const { error: deductErr } = await rpc('adjust_inventory_atomic', {
    p_product_id: productId, p_location_id: fromLocId, p_amount: -quantity,
    p_reason: reasons.out, p_tenant_id: tenantId,
  });
  if (deductErr) return `Deduct error (${productId}): ${why(deductErr)}`;
  const { error: addErr } = await rpc('adjust_inventory_atomic', {
    p_product_id: productId, p_location_id: toLocId, p_amount: +quantity,
    p_reason: reasons.in, p_tenant_id: tenantId,
  });
  if (addErr) {
    const { error: backErr } = await rpc('adjust_inventory_atomic', {
      p_product_id: productId, p_location_id: fromLocId, p_amount: +quantity,
      p_reason: reasons.rollback, p_tenant_id: tenantId,
    });
    if (backErr) console.error('[vanStockMove] rollback failed:', productId, backErr);
    return `Add error (${productId}): ${backErr ? addErr.message : why(addErr)}`;
  }
  return null;
}

export async function moveVanStock(rpc, { items, fromLocId, toLocId, tenantId, userId = null, note, reasons }) {
  let transferred = 0;
  let atomic = true;
  const errors = [];
  for (const { productId, quantity } of items || []) {
    if (!quantity || quantity <= 0) continue;
    if (atomic) {
      const { error } = await rpc('transfer_inventory_atomic', {
        p_product_id:       productId,
        p_from_location_id: fromLocId,
        p_to_location_id:   toLocId,
        p_qty:              quantity,
        p_tenant_id:        tenantId,
        p_user_id:          userId,
        p_note:             note,
      });
      if (!error) { transferred++; continue; }
      if (!isMissingRpcFunction(error)) {
        console.error('[vanStockMove] transfer_inventory_atomic failed:', productId, error);
        errors.push(`Deduct error (${productId}): ${why(error)}`);
        continue;
      }
      atomic = false;   // nothing ran; this database has the old path only
    }
    const err = await legacyMove(rpc, { productId, quantity, fromLocId, toLocId, tenantId, reasons });
    if (err) { console.error('[vanStockMove]', err); errors.push(err); continue; }
    transferred++;
  }
  return { transferred, errors };
}
