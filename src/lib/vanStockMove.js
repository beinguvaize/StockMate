import { classifyError } from './errorCodes';
import { mayHaveCommitted, messageOf } from './serverReach';
import { stockMoveKey } from './resendKeys';

/**
 * Van load / unload: move each line from one location to another with
 * transfer_inventory_atomic, one transaction per product that locks the source
 * row and refuses (TRANSFER_SHORT) instead of clamping at 0.
 *
 * Each line carries an id (p_op_id, 20270276) that is kept until the server
 * answers: sending the line again after a lost answer moves it once. The server
 * answers false when the first try had already moved it.
 *
 * There is no second way to move: the old pair of adjust_inventory_atomic calls
 * (out, in, put back) could leave the goods in both places when an answer was lost.
 *
 * rpc:  (name, params) => Promise<{ data, error }>, error with its HTTP status
 * keys: createResendKeys(), living as long as the screen
 *
 * Returns { transferred, errors, unconfirmed, already }. Errors are
 * 'Deduct error (<id>): ...', which vehiclesView.transferOutcome reads per line;
 * unconfirmed / already are product ids, left out when there are none.
 */

/** Why a line did not move. A busy server (a deadlock among them) refused it whole: said in plain words, with the support code. */
const why = (error) => (classifyError(error).code === 'SRV-02' && !mayHaveCommitted(error)
  ? 'The server was busy, so this did not move. Try again. (SRV-02)' : messageOf(error) || 'The server did not answer.');

export async function moveVanStock(rpc, keys, { items, fromLocId, toLocId, tenantId, userId = null, note }) {
  let transferred = 0;
  const errors = [];
  const unconfirmed = [];
  const already = [];
  for (const { productId, quantity } of items || []) {
    if (!quantity || quantity <= 0) continue;
    const key = stockMoveKey({ productId, fromLocId, toLocId, quantity });
    const { data, error } = await rpc('transfer_inventory_atomic', {
      p_product_id:       productId,
      p_from_location_id: fromLocId,
      p_to_location_id:   toLocId,
      p_qty:              quantity,
      p_tenant_id:        tenantId,
      p_user_id:          userId,
      p_note:             note,
      p_op_id:            keys.take(key),
    });
    if (error) {
      console.error('[vanStockMove] transfer_inventory_atomic failed:', productId, error);
      errors.push(`Deduct error (${productId}): ${why(error)}`);
      if (mayHaveCommitted(error)) unconfirmed.push(productId);
      continue;
    }
    keys.done(key);
    transferred++;
    if (data === false) already.push(productId);
  }
  return { transferred, errors, ...(unconfirmed.length && { unconfirmed }), ...(already.length && { already }) };
}
