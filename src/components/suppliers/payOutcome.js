import { classifyWriteFailure } from '../../lib/writeOutcome';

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
  const f = classifyWriteFailure(error, { noun: 'payment' });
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
