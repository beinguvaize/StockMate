/**
 * The error card the payment step shows when a save did not go through.
 * ==========================================================================
 *
 * The app's error codes (lib/errorCodes.js): an outcome headline that is true,
 * a code, one sentence, two actions, a reference under Details.
 *
 *   could not store here, offline   Not sent      nothing left this computer
 *   connection dropped               May have saved  NEVER "Not saved"
 *   server refused                   Not saved     the server's own sentence
 *   anything thrown while saving     May have saved
 */
import { classifyError, OUTCOME, OUTCOME_LABEL, errorCodeInfo } from '../../../lib/errorCodes';
import { announcePlanEnded } from '../../../lib/planLock';

/**
 * process_sale raises `MARKER: a readable sentence` when the shop's own rule
 * says no. These are REFUSALS, not failures: the bill is fine, so the card
 * names the rule and everything typed stays for the cashier to change.
 */
export const REFUSALS = [
  ['CREDIT_LIMIT_EXCEEDED', 'Credit limit reached'],
  ['NEGATIVE_STOCK_BLOCKED', 'Not enough stock'],
  ['PLAN_BILL_LIMIT', 'Monthly bill limit reached'],
  ['PLAN_USER_LIMIT', 'Login limit reached'],
  ['PLAN_ENDED', 'Plan ended'],
];

/** The readable part of a server refusal: the sentence after its marker. */
export function refusalSentence(raw) {
  const text = String(raw || '').trim();
  const hit = REFUSALS.find(([marker]) => text.includes(marker));
  return hit ? text.replace(new RegExp(`^.*${hit[0]}:\\s*`), '') : text;
}

/** The rule's name for a refusal ("Credit limit reached"), or null. */
export function refusalTitle(raw) {
  const text = String(raw || '');
  const hit = REFUSALS.find(([marker]) => text.includes(marker));
  return hit ? hit[1] : null;
}

const card = (code, outcome, sentence, extra = {}) => {
  const info = errorCodeInfo(code);
  return {
    code: info.code, title: info.title, outcome, headline: OUTCOME_LABEL[outcome],
    sentence, advice: info.advice, mayHaveSaved: outcome === OUTCOME.MAY_HAVE_SAVED, ...extra,
  };
};

/**
 * The card for a placeSale result (or a thrown error).
 * @param {object|null} result  onPlaceSale's answer
 * @param {{thrown?: any}} o    an exception from the save itself
 */
export function posSaveFailure(result, { thrown } = {}) {
  if (thrown) {
    const c = classifyError(thrown, { sent: true });
    return card(c.code, OUTCOME.MAY_HAVE_SAVED,
      'Something went wrong while saving, so it may have reached the server. Nothing was printed. Check Sales history before trying again.',
      { raw: thrown });
  }
  const err = result?.error;
  if (!err) return null;
  // Plan ended (PLAN-03, state read before it ended): the renew poster opens.
  announcePlanEnded(err);

  if (result.notSaved || err.code === 'LOCAL_WRITE_FAILED') {
    const why = String(err.message || 'This computer could not store it.').trim();
    return card('NET-01', OUTCOME.NOT_SENT,
      `${why} There is no internet either, so nothing was sent and nothing was printed. Connect, then try again.`,
      { raw: err });
  }

  if (result.unconfirmed) {
    const c = classifyError(err, { sent: true });
    const code = c.outcome === OUTCOME.MAY_HAVE_SAVED ? c.code : 'NET-02';
    return card(code, OUTCOME.MAY_HAVE_SAVED,
      "Couldn't confirm this sale: the connection dropped before the server answered. Nothing was printed. Check Sales history before trying again.",
      { raw: err });
  }

  const c = classifyError(err, { sent: true });
  const sentence = refusalSentence(err.message) || c.advice;
  const rule = refusalTitle(err.message);
  // A refusal is the server's answer, so it is known not to have saved.
  const outcome = !rule && c.outcome === OUTCOME.MAY_HAVE_SAVED ? OUTCOME.MAY_HAVE_SAVED : OUTCOME.NOT_SAVED;
  const out = card(c.code, outcome, sentence, { raw: err });
  // A refusal says which rule, e.g. "Not saved · Credit limit reached".
  return rule ? { ...out, headline: `${out.headline} · ${rule}`, refusal: rule } : out;
}
