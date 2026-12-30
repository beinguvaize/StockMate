import { classifyWrite } from '../../lib/serverReach';
import { formatCurrency } from '../../lib/utils';

/**
 * What the Pay dialog says when a payment call fails.
 *
 *   transport failure  the request may have committed. Never "Not saved".
 *                      unconfirmed = true: fields lock, the dialog offers a
 *                      re-check, and for a whole-supplier payment also a retry
 *                      (same payment id, which the server pays only once).
 *   server rejection   the server said no and wrote nothing: show its reason.
 *
 *   line   true for a bill-line payment (settle_purchase_payment), which has
 *          no replay guard yet, so it must not invite a retry.
 */
export function payOutcome(error, { line = false } = {}) {
  const f = classifyWrite(error, { noun: 'payment' });
  if (f.maySaved) {
    return {
      unconfirmed: true,
      tone: 'warn',
      canRetry: !line,
      text: line
        ? `${f.title}. It may have been saved. Check the ledger before paying again. (${f.detail})`
        : `${f.title}. It may have been saved. Reload to check, or try again: it is the same payment and will not be paid twice. (${f.detail})`,
    };
  }
  return { unconfirmed: false, tone: 'bad', canRetry: true, text: `${f.title}: ${f.detail}` };
}

/** What the dialog says for an answer of usePayCheck's askLost; nothing for 'go'. */
export const STOPPED = {
  no: 'Nothing was sent.',
  gone: 'Nothing was sent.',
  stop: 'Nothing was sent: an earlier payment on a bill here had no clear answer, so the bill is read again first.',
};

/**
 * Why Pay waits, in the shape HeldButton takes: the figures are a saved copy
 * (lib/moneyGate), what is paid is off the list, or the bills are not read yet.
 *
 *   answer  hooks/useSupplierBillsAnswer: 'waiting' | 'answered' | 'failed'
 *   gone    what is off the list, or falsy
 *   waiting what waits to be sent from this computer for them, or for the line; left: what is due without it
 *   refused words when a refused payment in the queue stands in the way (lib/waitingSupplierPayments refusedHold)
 */
export function payHold({ moneyHold, answer, gone, waiting = 0, left = 0, refused = null }) {
  if (moneyHold?.held) return moneyHold;
  if (answer === 'waiting') return { held: true, reason: 'Reading their bills first, to say what is owed.' };
  if (answer === 'failed') return { held: true, reason: 'Paying waits until their bills can be read.' };
  if (!gone && refused) return { held: true, reason: refused };
  if (!gone && waiting > 0.005 && left <= 0.005) {
    return { held: true, reason: `${formatCurrency(waiting)} is already covered by a payment waiting to be sent from this computer. Nothing more is due.` };
  }
  return gone ? { held: true, reason: `${gone} is not on the list any more.` } : null;
}
