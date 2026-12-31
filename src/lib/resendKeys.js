import { generateUUID } from './utils';

/**
 * Op ids for writes the server guards against resends (p_op_id on
 * settle_sale_payment and adjust_inventory_atomic, migrations 20270104/05).
 *
 * The server can only ignore a resend if it carries the SAME id as the first
 * try. A failed request may still have committed (lib/writeOutcome.js), so the
 * cashier's next press of the same button must reuse the id, and only a
 * confirmed success may retire it.
 *
 *   take(key)  the id for this action, made on first use and kept until done
 *   done(key)  the action is confirmed; the next one gets a fresh id
 *
 * The key names the action as the cashier sees it (bill + amount), so
 * pressing Pay again for the same amount after an error is the same payment,
 * while a later payment of a different amount is a new one. A refusal leaves
 * no claim on the server (the call rolls back whole), so reusing its id is safe.
 */
export function createResendKeys(makeId = generateUUID) {
  const open = new Map();
  return {
    take(key) {
      if (!open.has(key)) open.set(key, makeId());
      return open.get(key);
    },
    done(key) {
      open.delete(key);
    },
  };
}

/**
 * The key for "this stock adjustment": same product, place, amount, reason and
 * cost is the same adjustment while it is unconfirmed. After a confirmed
 * success the key is retired, so making the same adjustment again later is a
 * new one.
 */
export const stockAdjustKey = ({ productId, locationId, delta, reason, unitCost }) =>
  [productId, locationId ?? '', Number(delta), reason ?? '', unitCost ?? ''].join('|');

/**
 * The key for "move this much of this product from here to there" (Transfer
 * Stock, van load and unload; p_op_id of transfer_inventory_atomic, 20270276).
 * The note is not part of it: rewording the note does not make it another move.
 */
export const stockMoveKey = ({ productId, fromLocId, toLocId, quantity }) =>
  [productId, fromLocId, toLocId, Number(quantity)].join('|');

/** The key for "record this amount on this bill". */
export const salePaymentKey = (saleId, amount) => `${saleId}|${Number(amount)}`;

/**
 * settle_sale_payment with its op id: the same id until the server confirms,
 * a fresh one after. `rpc` is restRpc (or a stand-in in tests).
 */
export async function sendSalePayment(rpc, keys, { saleId, amount, tenantId }) {
  const key = salePaymentKey(saleId, amount);
  const res = await rpc('settle_sale_payment', {
    p_sale_id: saleId,
    p_amount: amount,
    p_tenant_id: tenantId,
    p_op_id: keys.take(key),
  });
  if (!res?.error) keys.done(key);
  return res;
}
