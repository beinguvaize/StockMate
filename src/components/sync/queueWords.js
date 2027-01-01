/** The words of Sync Diagnostics: what a queued entry is, why it was refused, what to do. */
import { errorCodeInfo } from '../../lib/errorCodes';
import { refTail } from '../../lib/utils';
import { canBeAsked, changeOf, isRefused, kindOf } from '../../lib/discardRefused';

export const count = (n, word) => `${n} ${word}${n === 1 ? '' : 's'}`;
const list = (parts) => (parts.length > 1 ? `${parts.slice(0, -1).join(', ')} and ${parts.at(-1)}` : parts[0] || '');
const KINDS = ['bill', 'payment', 'expense', 'product', 'change'];
const THINGS = {
  expenses: 'expense', clients: 'client', suppliers: 'supplier', products: 'product', accounts: 'account', users: 'login', estimates: 'estimate',
  account_transactions: 'cash book entry', process_purchase: 'purchase', adjust_inventory_atomic: 'stock change',
  settle_supplier_payment: 'supplier payment', settle_purchase_payment: 'supplier payment', sales: 'bill', edit_sale: 'change to a bill',
};

/** "Bill INV-0412", "Payment", "Change to expense". */
export function titleOf(op, about = {}) {
  const kind = kindOf(op);
  if (kind === 'bill') return `Bill ${about.number || refTail(op.payload?.p_id)}`.trim();
  if (kind === 'payment') return about.number ? `Payment on bill ${about.number}` : 'Payment';
  if (kind === 'expense') return 'Expense';
  if (kind === 'product') return `New product ${op.payload.name || ''}`.trim();
  const thing = THINGS[op.table] || op.table.replace(/_/g, ' ');
  const word = { insert: 'New', update: 'Change to', delete: 'Removal of' }[op.type];
  return word ? `${word} ${thing}` : thing[0].toUpperCase() + thing.slice(1);
}

/** What goes together: "a payment of ₹500.00 and 1 change". `payments`: [{ amount }]. */
export const withIt = (payments, changes, cash, first = 'a ') => list([
  payments.length === 1 && `${first}payment of ${cash(payments[0].amount)}`,
  payments.length > 1 && `${payments.length} payments of ${cash(payments.reduce((t, p) => t + p.amount, 0))}`,
  changes > 0 && count(changes, 'change'),
].filter(Boolean));

/** "Sends 3 bills, 1 payment and 1 change." */
export const sendsWords = (ops) => `Sends ${list(KINDS.map((kind) => [kind, ops.filter((op) => kindOf(op) === kind).length])
  .filter(([, n]) => n).map(([kind, n]) => count(n, kind)))}.`;

/** "2 bills refused, 1 waiting to send." */
export function stateWords(cards) {
  const failed = cards.filter((c) => c.op.status === 'FAILED');
  const refused = KINDS.map((kind) => [kind, failed.filter((c) => c.kind === kind).length]).filter(([, n]) => n).map(([kind, n]) => count(n, kind));
  const waiting = cards.length - failed.length;
  return `${[refused.length && `${list(refused)} ${failed.every((c) => isRefused(c.op)) ? 'refused' : 'not sent'}`, waiting && `${waiting} waiting to send`].filter(Boolean).join(', ')}.`;
}

/** The server's sentence without its tag in front ("NEGATIVE_STOCK_BLOCKED:"), which is for support. */
export const plainWords = (text) => String(text || '').replace(/^[A-Z][A-Z_]{4,}:\s*/, '');

/** The same as a whole sentence, with one full stop: some of the server's sentences bring their own. */
export const sentence = (text) => plainWords(text).trim().replace(/[.\s]*$/, '').replace(/([^!?])$/, '$1.');

/** { title, text } of a refusal. */
export const reasonOf = (op) => ({ title: op.lastCode && op.lastCode !== 'DB-06' ? errorCodeInfo(op.lastCode).title : null, text: plainWords(op.lastError) });

const FIX = {
  'DB-01': 'Press Retry', 'DB-02': 'Ask the shop owner to give your account access to this, then press Retry',
  'DB-03': 'Record the purchase or correct the stock, then press Retry', 'DB-04': 'Collect a payment or raise the credit limit, then press Retry',
  'PLAN-01': 'Upgrade the plan, then press Retry', 'SRV-03': 'Load the page again, then press Retry',
};
export function adviceOf(op) {
  if (!isRefused(op)) return 'The server gave no clear answer, so it may be saved already. Press Retry: a bill or a payment is not saved twice by that.';
  const fix = FIX[op.lastCode] || 'Correct the reason, then press Retry';
  const kind = kindOf(op);
  if (!canBeAsked(op)) return `${fix}.`;
  if (kind === 'change') return `${fix}. Discard takes it away only when the server does not have the ${changeOf(op).kind}.`;
  if (kind !== 'bill') return `${fix}. Or press Discard and ${kind === 'payment' ? 'record' : 'enter'} the ${kind} again.`;
  return `${fix}. Or press Discard and enter ${op.lastCode === 'DB-04' ? 'it again as a cash sale' : 'the bill again'}.`;
}
