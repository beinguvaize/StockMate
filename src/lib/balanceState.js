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

const r2 = (n) => Math.round((Number(n) || 0) * 100) / 100;

/**
 * The checkout's "Client account" block (approved mockup client-balance 5):
 * owes now, + this bill, - paying now, = after. Display only. `after` is the
 * figure the till already works out (lib posPayment owedAfterBill) and is
 * shown as given, never worked out again here; `paying` is what the save
 * counts as paid now (resolvePaid's paid, capped at the bill).
 *
 * Returns the words and plain figures; the screen formats them.
 *   now:    { state, label, abs }
 *   bill, paying: the two lines' figures
 *   after:  { state, label, abs, note, tone }
 * tone is the footer's colour: the after state's, except an advance that
 * this bill does not touch, which stays grey (nothing changes).
 */
export function clientAccountView({ owes, bill, paying, after, noteBase = owes, withoutThisBill = false }) {
  const now = balanceState(owes);
  const aft = balanceState(after);
  const base = balanceState(noteBase);
  // The note compares "after" with the client's real balance today. On an
  // edit the top line is the balance without this bill, so the two differ.
  const delta = r2((Number(after) || 0) - (Number(noteBase) || 0));
  const unchanged = Math.abs(delta) <= SETTLED_WITHIN;
  const NOW_LABEL = withoutThisBill
    ? { owes: 'Owes you (without this bill)', advance: 'Advance (without this bill)', settled: 'Settled (without this bill)' }
    : { owes: 'Owes you now', advance: 'Advance now', settled: 'Settled now' };
  const AFTER_LABEL = { owes: 'Will owe you after', advance: 'Advance left after', settled: 'Settled after' };
  let note;
  if (base.state === 'advance' && aft.state !== 'advance') note = { kind: 'usedUp' };
  else if (base.state === 'advance') note = unchanged ? { kind: 'same' } : { kind: 'used', amount: r2(base.abs - aft.abs) };
  else if (unchanged) note = { kind: 'same' };
  else note = delta > 0 ? { kind: 'more', amount: delta } : { kind: 'less', amount: -delta };
  return {
    now: { state: now.state, label: NOW_LABEL[now.state], abs: now.abs },
    bill: r2(bill),
    paying: r2(paying),
    after: {
      state: aft.state, label: AFTER_LABEL[aft.state], abs: aft.abs, note,
      tone: aft.state === 'advance' && unchanged ? 'settled' : aft.state,
    },
  };
}

/** The footer's small line: "₹2,240 more than now", "No change", "₹1,500 used", "Advance used up". */
export function accountNoteText(note, fmt) {
  switch (note?.kind) {
    case 'more': return `${fmt(note.amount)} more than now`;
    case 'less': return `${fmt(note.amount)} less than now`;
    case 'used': return `${fmt(note.amount)} used`;
    case 'usedUp': return 'Advance used up';
    default: return 'No change';
  }
}
