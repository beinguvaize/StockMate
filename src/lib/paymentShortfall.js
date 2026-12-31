import { formatCurrency } from './utils';

/**
 * What to tell the cashier when the server recorded less than was typed.
 *
 * The bill on screen can be behind the server. The server caps a payment at
 * what the bill still owes and answers success, so an answer has to be read
 * before the page may say "recorded". Null: all of it went on this bill.
 *
 * The page cannot tell a second payment from a second press for the same one
 * (the first was recorded, the row still showed Due). So money is only ever
 * given back IF the customer paid twice, never flatly.
 */
const LEAST = 0.005;
const num = (v) => Number(v) || 0;

/**
 * settle_sale_payment. `bill`: { paid, total } as the screen had it. A walk-in
 * bill's answer does not say how much was recorded; then only a bill that is
 * full when it should not be yet shows that somebody else paid on it.
 */
export function billShortfall(answer, amount, bill) {
  if (!answer) return null;
  if (answer.recorded != null) {
    const got = Math.max(0, num(answer.recorded));
    if (got >= amount - LEAST) return null;
    if (got > LEAST) {
      return `Only ${formatCurrency(got)} more was recorded: that was all this bill still owed. If the customer gave you ${formatCurrency(amount)} on top of what was already recorded, give ${formatCurrency(amount - got)} back.`;
    }
    return num(answer.outstanding) > LEAST
      ? `Nothing was recorded on this bill, and it still owes ${formatCurrency(answer.outstanding)}. Look at its payments before recording this again.`
      : `This bill was already paid, so nothing more was recorded. If the customer paid you twice, give ${formatCurrency(amount)} back.`;
  }
  const left = num(bill?.total) - num(bill?.paid) - amount;
  if (answer.duplicate || answer.outstanding == null || num(answer.outstanding) > LEAST || left <= LEAST) return null;
  return `This bill is now fully paid, but ${formatCurrency(left)} should still have been due: another payment was recorded on it meanwhile. `
    + `Part of this ${formatCurrency(amount)} may not have been recorded. Check the cash book for this bill before keeping the money.`;
}

/**
 * settle_client_payment on one bill: the money is always the customer's, but
 * what this bill no longer owed went on their other bills or is an advance.
 */
export function clientShortfall(answer, amount, saleId, name) {
  if (!Array.isArray(answer?.on_bills)) {
    return answer?.duplicate && !num(answer.payment_row_amount)
      ? `Nothing was recorded on ${name} now: the server had this payment before, and its receipt is no longer there. Look at the customer's receipts before recording it again.`
      : null;
  }
  const sum = (rows) => rows.reduce((s, b) => s + num(b.amount), 0);
  const here = sum(answer.on_bills.filter((b) => b.sale_id === saleId));
  if (here >= amount - LEAST) return null;
  const others = answer.on_bills.filter((b) => b.sale_id !== saleId);
  const advance = num(answer.unallocated);
  const where = [
    others.length > 0 && `${formatCurrency(sum(others))} on ${others.length} other ${others.length === 1 ? 'bill' : 'bills'}`,
    advance > LEAST && `${formatCurrency(advance)} as an advance`,
  ].filter(Boolean).join(', ');
  const part = here > LEAST;
  const said = `${part ? `Only ${formatCurrency(here)} was still due on ${name}.` : `${name} was already paid.`} `
    + `${formatCurrency(amount - here)} was recorded for the customer instead${where ? `: ${where}` : ''}. `;
  // One receipt holds both parts: deleting it would take this bill's part off too.
  if (part) {
    return `${said}If the customer did not give ${formatCurrency(amount - here)} extra, or wants it back, `
      + `change this receipt to ${formatCurrency(here)}. Do not delete it.`;
  }
  return `${said}If the customer paid you only once, delete that receipt. If they paid twice and want it back, give it back and delete that receipt.`;
}
