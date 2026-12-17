/**
 * The reverse-collection dialog's rules that are not drawing: the amount
 * check, the one-op-id-per-opening session, and what a call's answer means.
 */
import { generateRef } from './utils';
import { mayHaveCommitted } from './serverReach';
import {
  reverseSaleCollection, reverseRefusal, rupees, isMissingFunction, NEEDS_NEW_OP,
} from './reverseCollection';

const r2 = (n) => Math.round((Number(n) || 0) * 100) / 100;

/** One per dialog opening. The id changes only if the server says it was used for something else. */
export function newReverseSession(makeId = () => generateRef('REV')) {
  const s = { makeId, opId: makeId() };
  return s;
}

/** '' when the typed amount can go to Review, else the sentence under the field. */
export function amountProblem(text, left, cur = '₹') {
  const raw = String(text ?? '').trim();
  if (raw === '') return 'Enter the amount to reverse.';
  const n = Number(raw);
  if (!Number.isFinite(n) || n <= 0) return 'The amount to reverse must be more than zero.';
  if (r2(n) > r2(left)) return `Only ${rupees(left, cur)} of this collection is left to reverse.`;
  if (Math.abs(n * 100 - Math.round(n * 100)) > 1e-6) return 'Use rupees and paise only (two decimals at most).';
  return '';
}

export const canReview = (amountText, left, reason) => amountProblem(amountText, left) === '' && String(reason || '').trim() !== '';

/**
 * Send the reversal. Answers:
 *   { kind: 'done', data }                 the server did it (or had already: data.duplicate)
 *   { kind: 'unconfirmed', error }         the answer never came: it MAY have saved; re-read, never "Not saved"
 *   { kind: 'missing' }                    the server has no such function yet
 *   { kind: 'refused', text, hint, error } the server said no, in plain words
 */
export async function sendReversal(session, { saleId, collectionId, amount, reason }, { cur = '₹', left = null, rpc } = {}) {
  const res = await reverseSaleCollection({ saleId, collectionId, amount: r2(amount), reason, opId: session.opId }, rpc);
  if (!res.error) return { kind: 'done', data: res.data || {} };
  const err = res.error;
  if (isMissingFunction(err)) return { kind: 'missing', error: err };
  const hint = String(err?.hint || '').toUpperCase();
  if (mayHaveCommitted(err) && !hint) return { kind: 'unconfirmed', error: err };
  if (NEEDS_NEW_OP.has(hint)) session.opId = session.makeId();
  return { kind: 'refused', hint, text: reverseRefusal(err, { cur, left }), error: err };
}

/** The amount the form starts with: all that is left, or the edit card's amount (never above what is left). */
export const defaultReverseAmount = (preset, left) => String(preset != null && Number.isFinite(Number(preset)) ? Math.min(Number(preset), left) : left);

/** The confirm step's words, from numbers (so they can be frozen at send time). */
export function confirmWords({ amount, total, paid, account = 'Cash', clientName = '', cur = '₹' }) {
  const n = Number(amount) || 0;
  const newPaid = Math.max(0, r2((Number(paid) || 0) - n));
  const due = Math.max(0, r2((Number(total) || 0) - newPaid));
  return {
    sentence: `${rupees(n, cur)} goes back out of ${account} today. Bill will show ${rupees(newPaid, cur)} paid, ${rupees(due, cur)} due.`,
    clientLine: clientName && clientName !== 'Walk-in' ? `${clientName} will owe ${rupees(n, cur)} more.` : null,
  };
}

/** After "could not confirm", did a re-read show the reversal landed? */
export function landedAfterReread(before, after) {
  // before / after: the chosen collection's `reversed` figure.
  return r2(after) > r2(before);
}
