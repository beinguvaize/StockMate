/**
 * The plain line after an edit that moved client receipt money (20270233).
 * ==========================================================================
 *
 * edit_sale answers with the receipt money on the bill before and after the
 * edit and where the difference went: other bills of the client (moved_to,
 * by id) and the client's advance (advance_change). Receipt money is the
 * client's, so a lower total re-spreads it instead of being refused; this
 * line is how the person learns it moved.
 *
 *   ₹450 of client receipt money no longer fits this bill: it is now
 *   Client One's advance.
 *   ₹450 of client receipt money no longer fits this bill: ₹400 went to
 *   Bill #0007 and ₹50 is now Client One's advance.
 *
 * Null when nothing moved off the bill (including an answer with no figures:
 * older servers return nothing).
 */
import { money } from '../../../lib/clientView';

const num = (v) => {
  const n = Number(v);
  return Number.isFinite(n) ? Math.round(n * 100) / 100 : 0;
};

export const billLabel = (saleId) => `Bill #${String(saleId || '').split('-').pop()}`;

/**
 * @param {object|null} answer  edit_sale's answer
 * @param {{clientName?: string, cur?: string, billName?: (id: string) => string}} o
 */
export function receiptMoveLine(answer, { clientName, cur = '₹', billName = billLabel } = {}) {
  if (!answer || typeof answer !== 'object') return null;
  const moved = num(answer.receipt_moved);
  if (!(moved > 0)) return null;
  const to = (Array.isArray(answer.moved_to) ? answer.moved_to : [])
    .map((m) => ({ id: m?.sale_id, amount: num(m?.amount) }))
    .filter((m) => m.id && m.amount > 0);
  const adv = num(answer.advance_change);
  const who = String(clientName || '').trim() ? `${String(clientName).trim()}'s` : "the client's";
  const parts = to.map((m) => `${money(m.amount, cur)} went to ${billName(m.id)}`);
  if (adv > 0) parts.push(`${money(adv, cur)} is now ${who} advance`);
  const head = `${money(moved, cur)} of client receipt money no longer fits this bill`;
  if (!parts.length) return `${head}.`;
  // One place: "it went to Bill #7" / "it is now X's advance".
  if (parts.length === 1) {
    const only = to.length === 1 && adv <= 0
      ? `it went to ${billName(to[0].id)}`
      : `it is now ${who} advance`;
    return `${head}: ${only}.`;
  }
  const last = parts.pop();
  return `${head}: ${parts.join(', ')} and ${last}.`;
}

/**
 * The cashier's line when the edit cut the bill's own money (till money):
 * "₹50 goes back to the customer." From edit_sale's own_reduced (20270233);
 * null when nothing was cut or the server did not say.
 */
export function ownReducedLine(answer, { cur = '₹' } = {}) {
  if (!answer || typeof answer !== 'object') return null;
  const cut = num(answer.own_reduced);
  return cut > 0 ? `${money(cut, cur)} goes back to the customer.` : null;
}

/**
 * The line when the client's receipt money filled the bill past the paid
 * that was typed (edit_sale's receipt_filled, 20270233): the bill shows more
 * than typed because the client's own money is put on it while there is room.
 *   "₹50 of Client One's receipt money was put on this bill."
 */
export function receiptFilledLine(answer, { clientName, cur = '₹' } = {}) {
  if (!answer || typeof answer !== 'object') return null;
  const filled = num(answer.receipt_filled);
  if (!(filled > 0)) return null;
  const who = String(clientName || '').trim() ? `${String(clientName).trim()}'s` : "the client's";
  return `${money(filled, cur)} of ${who} receipt money was put on this bill.`;
}
