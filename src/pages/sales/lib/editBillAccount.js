import { owedAfterBill } from './posPayment.js';

const r2 = (n) => Math.round((Number(n) || 0) * 100) / 100;

/**
 * The checkout "Client account" figures, edit-aware.
 *
 * A NEW bill: owes = the client's balance; after = owedAfterBill(balance, ...).
 *
 * EDITING a saved bill for the same client: the balance already holds what
 * this bill left unpaid (its saved total less its saved paid), so adding
 * "+ this bill" counted it twice. The block then starts from the balance
 * WITHOUT this bill:
 *   owesBefore = balance - max(0, oldTotal - oldPaid)
 *   after      = owesBefore + max(0, newTotal - newPaid)
 * and the "more / less than now" note still compares with the real balance.
 *
 * EDITING a bill that belonged to ANOTHER client (the client was changed on
 * the bill): the selected client's balance holds nothing of this bill, so it
 * is used as is, like a new bill. The old client's balance is never read.
 *
 * Display only: the till's save path never reads this.
 */
export function editBillAccount({ balance, clientId, edit, total, paidNow }) {
  const bal = r2(balance);
  const same = !!edit && edit.clientId != null && clientId != null
    && String(edit.clientId) === String(clientId);
  const left = same ? Math.max(0, r2((Number(edit.total) || 0) - (Number(edit.paid) || 0))) : 0;
  const owes = r2(bal - left);
  return {
    owes,
    after: owedAfterBill(owes, total, paidNow),
    withoutThisBill: same,
    noteBase: bal,
  };
}
