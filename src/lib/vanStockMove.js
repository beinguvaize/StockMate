import { mayHaveCommitted } from './serverReach';
import { stockMoveKey } from './resendKeys';
import { BUSY_MOVE, BUSY_RESEND, STOPPED_MOVE, STOPPED_RESEND, isBusyRefusal, plainReason } from './transferRefusal';

// Moves not yet confirmed, kept for the life of the tab: a reload or leaving
// the page must not give the same move a new id, or it is made twice.
const STORE = 'stockMoves';
let spare = {};   // when the browser refuses storage
const readMoves = () => {
  try {
    const kept = JSON.parse(sessionStorage.getItem(STORE));
    return kept && typeof kept === 'object' && !Array.isArray(kept) ? kept : {};   // damaged: start empty
  } catch { return spare; }
};
const writeMoves = (all) => {
  spare = all;
  try { sessionStorage.setItem(STORE, JSON.stringify(all)); } catch (e) { console.warn('[vanStockMove] could not keep the move id:', e); }
};
const moveName = (tenantId, move) => `${tenantId}|${stockMoveKey(move)}`;

/**
 * A load or unload that stopped before anything was sent (a stock place could
 * not be read). A line whose earlier try got no answer is still not confirmed;
 * of the others nothing moved. `way` is what moveVanStock kept: 'load:<vehicle>'.
 */
export function stoppedVanMove(tenantId, way, items, message) {
  const kept = Object.entries(readMoves());
  const unconfirmed = (items || []).filter(({ productId, quantity }) => kept.some(([name, m]) => m?.lost && m.way === way
    && name.startsWith(`${tenantId}|${productId}|`) && name.endsWith(`|${Number(quantity)}`))).map((i) => i.productId);
  if (!unconfirmed.length) return { success: false, transferred: 0, errors: [message] };
  return {
    success: false, transferred: 0, unconfirmed,
    errors: items.map(({ productId }) => `Deduct error (${productId}): ${unconfirmed.includes(productId) ? STOPPED_RESEND : STOPPED_MOVE}`),
  };
}

/** A try of exactly this move got no answer, so sending it again cannot move it twice. */
export const isUnconfirmedMove = (tenantId, move) => !!readMoves()[moveName(tenantId, move)]?.lost;

/**
 * The id to send a move with: the same as last time until the server confirms
 * that exact move. Nothing else gives it up: other moves of the product (another
 * place or quantity) leave it, or sending it again later would move it twice.
 * An old id costs at most one press that says it had already moved.
 *
 *   id        p_op_id
 *   wasLost   an earlier try got no answer
 *   failed(e) this try failed with `e`
 *   done()    confirmed
 */
export function openMove(keys, tenantId, move, way) {
  const name = moveName(tenantId, move);
  const all = readMoves();
  const wasLost = !!all[name]?.lost;
  const id = all[name]?.id || keys.take(name);
  all[name] = { id, lost: true, ...(way && { way }) };   // until the server answers: a reload may come first
  writeMoves(all);
  return {
    id,
    wasLost,
    failed(error) {
      const now = readMoves();
      // A refusal says nothing about an earlier try that got no answer.
      if (!now[name] || wasLost || mayHaveCommitted(error)) return;
      now[name].lost = false;
      writeMoves(now);
    },
    done() {
      keys.done(name);
      const now = readMoves();
      delete now[name];
      writeMoves(now);
    },
  };
}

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
 * way:  'load:<vehicle>' or 'unload:<vehicle>', for stoppedVanMove
 *
 * Returns { transferred, errors, unconfirmed, already }. Errors are
 * 'Deduct error (<id>): ...', which vehiclesView.transferOutcome reads per line;
 * unconfirmed / already are product ids, left out when there are none.
 */

/** Why a line did not move, in words for the screen; never a gateway's HTML page. */
const why = (error, wasLost) => (isBusyRefusal(error)
  ? (wasLost ? BUSY_RESEND : BUSY_MOVE)
  : plainReason(error) || 'The server did not answer.');

export async function moveVanStock(rpc, keys, { items, fromLocId, toLocId, tenantId, userId = null, note, way }) {
  let transferred = 0;
  const errors = [];
  const unconfirmed = [];
  const already = [];
  for (const { productId, quantity } of items || []) {
    if (!quantity || quantity <= 0) continue;
    const move = openMove(keys, tenantId, { productId, fromLocId, toLocId, quantity }, way);
    const { data, error } = await rpc('transfer_inventory_atomic', {
      p_product_id:       productId,
      p_from_location_id: fromLocId,
      p_to_location_id:   toLocId,
      p_qty:              quantity,
      p_tenant_id:        tenantId,
      p_user_id:          userId,
      p_note:             note,
      p_op_id:            move.id,
    });
    if (error) {
      console.error('[vanStockMove] transfer_inventory_atomic failed:', productId, error);
      move.failed(error);
      errors.push(`Deduct error (${productId}): ${why(error, move.wasLost)}`);
      if (mayHaveCommitted(error) || (move.wasLost && isBusyRefusal(error))) unconfirmed.push(productId);
      continue;
    }
    move.done();
    transferred++;
    if (data === false) already.push(productId);
  }
  return { transferred, errors, ...(unconfirmed.length && { unconfirmed }), ...(already.length && { already }) };
}
