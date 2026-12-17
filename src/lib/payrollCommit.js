/**
 * Paying staff from the web, the way the phone does it.
 *
 * Both steps go to the server: `payroll-run` costs the run at the moment of
 * paying (another device may have marked attendance or paid someone since the
 * screen opened), and process_payroll_run saves exactly the lines it returned.
 * The browser adds nothing up. The run id is made once per run on screen and
 * sent with every try, so pressing again after a lost reply returns the run
 * already saved instead of paying twice.
 *
 * `cost` and `save` are passed in so this can be tested without a network.
 */
import { classifyWriteFailure } from './writeOutcome.js';
import { isServerUnreachable, UNREACHABLE_TEXT } from './serverReach.js';

/**
 * How a failed pay-run save is read. A gateway 504 "upstream request timeout"
 * is the server NOT answering: process_payroll_run may have committed behind
 * it (a real run did, at 13:32 on a stall day), so it is "may already be
 * saved", never "Not saved". lib/writeOutcome alone reads that bare gateway
 * body as a refusal.
 */
export function classifyPayFailure(error, { noun = 'pay run' } = {}) {
  // The run id is already taken (23505): an earlier press of this same run
  // committed, and reading it back did not work. It IS saved; "Not saved.
  // duplicate key" read as the opposite.
  // 20270224: another saved run already paid these people for some of these
  // dates and this run did not net it off. The server refused: nothing paid.
  if (String(error?.code || '') === 'PT409') {
    return {
      kind: 'REPEAT', maySaved: false, repeat: true, title: 'Already paid',
      detail: String(error?.message || '').trim(), hint: String(error?.hint || '').trim(),
    };
  }
  if (error?.alreadySaved) {
    return {
      kind: 'ALREADY_SAVED', maySaved: false, alreadySaved: true, title: `This ${noun} is already saved`,
      detail: String(error?.message || '').trim(),
    };
  }
  if (isServerUnreachable(error)) {
    const detail = String(error?.message || error || '').trim();
    return {
      kind: 'UNCONFIRMED', maySaved: true, title: `Couldn't confirm this ${noun}`,
      detail: detail || 'The server did not answer.',
    };
  }
  return classifyWriteFailure(error, { noun });
}

/**
 * The sentence when the run could not be costed: nothing was sent to be saved
 * by THIS press. When the press before it may already have saved (its reply
 * was lost), that is still true and still said: costing failing now does not
 * make the earlier press "not saved".
 */
export function costFailureText(error, { maySavedBefore = false, again = 'Press again' } = {}) {
  const unreachable = isServerUnreachable(error);
  const reason = String(error?.message || '').trim();
  if (!maySavedBefore) {
    return unreachable ? UNREACHABLE_TEXT : `Nothing was paid: the pay figures could not be worked out. ${reason}`.trim();
  }
  const thisPress = unreachable
    ? 'This press could not reach the server, so it sent nothing.'
    : `This press sent nothing: the pay figures could not be worked out${reason ? ` (${reason})` : ''}.`;
  return `The last press may already be saved: the server did not confirm it. ${thisPress} ${again}: if it did go through, nobody is paid twice.`;
}

/**
 * A 23505 from process_payroll_run on THIS run's payroll row: constraint
 * payroll_pkey with the key exactly the run id. Only that means "saved" (by
 * an earlier press). A collision on an expense or advance-entry key means
 * this call's own insert rolled back: nothing was saved.
 */
export function isRunOwnKeyCollision(error, runId) {
  if (!error || String(error.code || '') !== '23505' || !runId) return false;
  const text = `${error.message || ''} ${error.details || ''}`;
  return text.includes('"payroll_pkey"') && text.includes(`Key (id)=(${runId})`);
}

const num = (v) => {
  const n = Number(v);
  return Number.isFinite(n) ? n : 0;
};

/**
 * Pay a run.
 *
 *   cost()            -> the server's answer for the run on screen (fresh)
 *   save(record, id)  -> usePayroll.processPayroll
 *   shownTotal        the total the person agreed to on screen
 *   acknowledged      they ticked "pay these dates again anyway"
 *
 * Outcomes:
 *   { status: 'saved', result, data }
 *   { status: 'nothing', data }            nothing is owed for these dates
 *   { status: 'confirm', data }            dates already paid: must be ticked first
 *   { status: 'changed', data }            the figures moved since they were shown
 *   { status: 'cost-failed', error }       could not ask the server; nothing was saved
 *   { status: 'failed', failure, data }    the save failed; `failure.maySaved`
 *                                          says whether it may have gone through
 */
export async function payRun({ cost, save, runId, method, shownTotal, acknowledged = false }) {
  let data;
  try {
    data = await cost();
  } catch (error) {
    return { status: 'cost-failed', error };
  }
  const total = num(data?.run?.totalNet);
  if (total <= 0) return { status: 'nothing', data };
  if (shownTotal != null && Math.round(total) !== Math.round(num(shownTotal))) return { status: 'changed', data };
  if (data.mustConfirm && !acknowledged) return { status: 'confirm', data };

  const result = await save({
    period: data.period,
    paymentMethod: method,
    items: data.run.items,
    processedAt: new Date().toISOString(),
    // The runs this costing saw (20270224): the server refuses only a run
    // saved since, which these figures did not net off.
    seenRunIds: data.seenRunIds,
  }, runId);
  if (result?.success) return { status: 'saved', result, data };
  return { status: 'failed', data, failure: classifyPayFailure(result?.error, { noun: 'pay run' }) };
}

/**
 * Pay one person what the server says they are owed for a window: the
 * panel's "Pay ₹7,000" and the profile's "Pay now". The person is switched
 * into the run even when on leave -- pressing Pay is the decision to pay them.
 * Only their line is saved.
 */
export async function payOne({ cost, save, runId, method, employeeId, shownAmount }) {
  let data;
  try {
    data = await cost([employeeId]);
  } catch (error) {
    return { status: 'cost-failed', error };
  }
  const line = (data?.run?.items || []).find((i) => String(i.employeeId) === String(employeeId));
  if (!line || num(line.netPay) <= 0) return { status: 'nothing', data, line: line || null };
  if (shownAmount != null && Math.round(num(line.netPay)) !== Math.round(num(shownAmount))) {
    return { status: 'changed', data, line };
  }
  const result = await save({
    period: data.period,
    paymentMethod: method,
    items: [line],
    processedAt: new Date().toISOString(),
    seenRunIds: data.seenRunIds,
  }, runId);
  if (result?.success) return { status: 'saved', result, data, line };
  const failure = classifyPayFailure(result?.error, { noun: 'payment' });
  if (failure.repeat) {
    // A run saved since this was costed: work the amount out again with it
    // counted, so the screen shows what is still owed now.
    try {
      const again = await cost([employeeId]);
      const now = (again?.run?.items || []).find((i) => String(i.employeeId) === String(employeeId)) || null;
      return { status: 'failed', data: again, line: now, recosted: true, failure };
    } catch {
      return { status: 'failed', data, line, failure };
    }
  }
  return { status: 'failed', data, line, failure };
}

/** The sentence under a failed pay. Never "Not saved" when it may have saved. */
export function payFailureText(failure, { again = 'Press Confirm again' } = {}) {
  if (!failure) return '';
  if (failure.repeat) return [failure.detail, failure.hint].filter(Boolean).join(' ');
  if (failure.alreadySaved) {
    return `${failure.title}: an earlier press went through, so nothing was paid twice. Close this and check the payroll history.`;
  }
  if (failure.maySaved) {
    return `This may already be saved: the server did not confirm it. ${again}: if it did go through, nobody is paid twice. (${failure.detail})`;
  }
  return `Not saved. ${failure.detail}`;
}
