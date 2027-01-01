/**
 * The words for cash that reached the books after a day was settled. The usual
 * case: bills made offline, whose cash was in the drawer at the last count. That
 * count came out over by it, the next one comes out short by it, and nobody took
 * anything. So the words start from that: the count was right.
 */
import { addUp } from './dayBook';

const WHAT = 'Bills, payments or changes of earlier days, saved later.';

/**
 * What of the last count's difference the late cash explains; null for none.
 *   late    the day's late cash (below 0: paid out)
 *   last    the last closed day { date, physical_cash, variance }
 *   opening the day's saved opening, null when it has none
 * { date, was, amount, whole }: `was` the difference posted then, `amount` how
 * much of it is this cash, `whole` when that is all of both.
 */
export function explainedBy(late, last, opening = null) {
  const was = Number(last?.variance) || 0;
  if (!late || !was || (was > 0) !== (late > 0) || last.physical_cash == null) return null;
  if (opening !== null && addUp(opening) !== addUp(last.physical_cash)) return null; // counted again since
  return { date: last.date, was, amount: Math.min(Math.abs(was), Math.abs(late)), whole: addUp(was) === addUp(late) };
}

/** Under "Arrived after the close". `typed`: the day has an opening somebody entered. */
export function lateWords(late, explained, { typed = false, money, day }) {
  if (explained) {
    const { date, was, amount, whole } = explained;
    const [over, short] = late > 0 ? ['over', 'short'] : ['short', 'over'];
    const end = `Today's count will${whole ? '' : ' then'} be ${money(amount)} ${short}, which cancels that.${late > 0 ? ' No cash is missing.' : ''}`;
    const why = late > 0 ? 'this cash was already in the drawer' : 'this cash was already paid out';
    return whole
      ? `Your count of ${day(date)} was right. It was ${money(Math.abs(was))} ${over} because ${why}, and was entered here later. ${end}`
      : `Your count of ${day(date)} was ${money(Math.abs(was))} ${over}. If ${why}, that count was right. ${end}`;
  }
  return typed ? `${WHAT} If your opening count already ${late > 0 ? 'had' : 'was without'} this cash, save the opening again.` : WHAT;
}

/** Under the difference of today's count, where somebody would look for the cash; null for nothing to say. */
export function countWords(diff, late, explained, { money, day }) {
  if (!explained || !diff || (diff > 0) === (late > 0)) return null;
  const { date, was, amount } = explained;
  const rest = addUp(Math.abs(diff), -amount);
  if (rest < 0) return null;
  const then = `the ${money(Math.abs(was))} ${was > 0 ? 'over' : 'short'} of ${day(date)}`;
  return rest === 0 ? `${late > 0 ? 'No cash is missing. ' : ''}This cancels ${then}.`
    : `${money(amount)} of this cancels ${then}. The other ${money(rest)} is today's.`;
}
