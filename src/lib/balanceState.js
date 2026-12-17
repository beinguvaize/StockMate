/**
 * How a client's balance is shown: one figure, never negative, three words.
 * `amount` is the books' signed balance (positive = the client owes the
 * shop, negative = the client holds an advance). Display only: the number
 * itself is never changed here. Within half a rupee counts as settled, the
 * phone app's own threshold.
 */
export const SETTLED_WITHIN = 0.5;

export const BALANCE_WORDS = { owes: 'Owes you', advance: 'Advance', settled: 'Settled' };

export function balanceState(amount) {
  const n = Number(amount);
  const v = Number.isFinite(n) ? n : 0;
  const abs = Math.abs(v);
  const state = abs <= SETTLED_WITHIN ? 'settled' : v > 0 ? 'owes' : 'advance';
  return { state, abs: state === 'settled' ? 0 : abs, word: BALANCE_WORDS[state] };
}
