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
 * A client's credit bill whose Received was typed below its stored paid
 * (20270236 keeps the stored paid; edit_sale's paid_kept, 20270233 answer):
 * "Paid stays ₹300: it comes from Client One's payments." Null otherwise.
 */
export function paidKeptLine(answer, { clientName, cur = '₹' } = {}) {
  if (!answer || typeof answer !== 'object' || answer.paid_kept == null) return null;
  const kept = num(answer.paid_kept);
  const who = String(clientName || '').trim() ? `${String(clientName).trim()}'s` : "the client's";
  return `Paid stays ${money(kept, cur)}: it comes from ${who} payments.`;
}
