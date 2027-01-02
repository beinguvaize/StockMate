/**
 * The words for cash that reached the books after a day was settled. The usual
 * case: bills made offline, whose cash was in the drawer at the last count. That
 * count came out over by it and the next one comes out short by it. The app sees
 * the amounts, not the drawer: so "probably", and never that nothing is missing.
 */
import { addUp } from './dayBook';

/** Where over or short would stand, while the server has not said what came late. */
export const NO_DIFFERENCE = 'The difference is shown once the cash that arrived after the close is read.';
const WHAT = 'Bills, payments or changes of earlier days, saved later.';

/**
 * What of the last count's difference the late cash explains; null for none.
 *   late    the day's late cash (below 0: paid out)
 *   last    the last closed day { date, physical_cash, variance, late_cash }. Late cash
 *           of its own, the other way, was its difference before: only the rest counts.
 *   opening the day's saved opening, null when it has none. Only the last count itself
 *           is surely not a new one: a figure equal to the cash carried over days nobody
 *           closed can have been counted with the late cash in the drawer.
 * { date, was, amount, whole }: `was` the difference posted then, `amount` how
 * much of it is this cash, `whole` when that is all of both.
 */
export function explainedBy(late, last, opening = null) {
  const was = Number(last?.variance) || 0;
  if (!late || !was || (was > 0) !== (late > 0) || last.physical_cash == null) return null;
  if (opening !== null && addUp(opening) !== addUp(last.physical_cash)) return null; // can be counted since
  const own = Number(last.late_cash) || 0;
  const rest = (own > 0) === (was > 0) ? Math.abs(was) : addUp(Math.abs(was), -Math.abs(own));
  if (rest <= 0) return null;
  const amount = Math.min(rest, Math.abs(late));
  return { date: last.date, was, amount, whole: amount === addUp(Math.abs(was)) && amount === addUp(Math.abs(late)) };
}

/**
 * Under "Arrived after the close". `typed`: the day has a saved opening. `locked`: a
 * closed day has no count to come.
 */
export function lateWords(late, explained, { typed = false, locked = false, money, day }) {
  if (explained) {
    const { date, was, amount, whole } = explained;
    const [over, short] = late > 0 ? ['over', 'short'] : ['short', 'over'];
    const then = late > 0 ? `${whole ? 'was probably' : 'may have been'} in the drawer then` : `${whole ? 'was probably' : 'may have been'} paid out by then`;
    return `${day(date)} was counted ${money(Math.abs(was))} ${over}. This cash ${then} and entered here later.`
      + (locked ? '' : ` If so, today's count will be ${money(amount)} ${short}, and ${whole ? 'the two cancel out' : 'that much cancels out'}.`);
  }
  return typed && !locked ? `${WHAT} If your opening count ${late > 0 ? 'already had' : 'was already without'} this cash, save the opening again.` : WHAT;
}

/** Under the difference of today's count, where somebody would look for the cash; null for nothing to say. */
export function countWords(diff, late, explained, { money, day }) {
  if (!explained || !diff || (diff > 0) === (late > 0)) return null;
  const { date, was, amount } = explained;
  const rest = addUp(Math.abs(diff), -amount);
  if (rest < 0) return null;
  const then = `the ${money(Math.abs(was))} ${was > 0 ? 'over' : 'short'} on ${day(date)}`;
  const all = addUp(Math.abs(was), -amount) === 0;
  if (rest > 0) return `${money(amount)} of this is probably ${all ? '' : 'part of '}${then}. The other ${money(rest)} is today's.`;
  return `${all ? `Same amount as ${then}. The two probably cancel out.` : `Probably part of ${then}.`} If not, check the cash.`;
}
