/**
 * Words for the sync button about ops the server has refused for good
 * (outbox status FAILED). They stay in the outbox and are retried on every
 * sync, but they will not go through by themselves, so the count stays on
 * the button until someone deals with them in Sync Diagnostics.
 *
 *   failedLabel(2, 2) -> "2 bills not sent"
 *   failedLabel(1, 0) -> "1 change not sent"
 *   failedLabel(0, 0) -> null
 *
 * When bills and other changes both failed, the bills are what is named:
 * they are what the cashier has to act on.
 */
export function failedLabel(failed, failedBills) {
  if (!failed) return null;
  if (failedBills) return `${failedBills} bill${failedBills === 1 ? '' : 's'} not sent`;
  return `${failed} change${failed === 1 ? '' : 's'} not sent`;
}
