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

/**
 * Changes still waiting to go, refused ones left out.
 *
 * OfflineContext's pendingCount is this shop's whole outbox (outboxSummary
 * `mine`), and that INCLUDES the refused ops (`mineFailed`): they stay in the
 * outbox until dealt with. "Waiting to send" means "Sync now will send these",
 * so the refused ones are taken off and shown apart as not sent. The outbox
 * itself is not touched.
 */
export function waitingToSend(pendingCount, failedCount) {
  return Math.max(0, (Number(pendingCount) || 0) - (Number(failedCount) || 0));
}

/**
 * The desktop top bar's one sync control: which word, which colour.
 *
 * Order when two are true (today's order): not sent, then offline, then
 * N to send, then syncing, else the quiet "Synced".
 *
 *   tone  bad    red     refused by the server; stays until dealt with
 *         grace  amber   offline with the grace deadline near
 *         off    grey    offline, nothing to do
 *         wait   amber   N to send
 *         busy   amber   syncing now
 *         quiet  green   synced; no fill until hover / focus / open
 *
 * `graceNear` is the offline grace window from useOfflineGrace when it is
 * close enough to warn about (graceNearlyUp), else null.
 */
export function syncControlView({ online, syncing, pendingCount, failedCount = 0, failedBills = 0, graceNear = null }) {
  const notSent = failedLabel(failedCount, failedBills);
  const waiting = waitingToSend(pendingCount, failedCount);
  let tone = 'quiet';
  let label = 'Synced';
  if (notSent) { tone = 'bad'; label = notSent; }
  else if (!online && graceNear) { tone = 'grace'; label = `Offline, ${graceNear.daysLeft} days left`; }
  else if (!online) { tone = 'off'; label = 'Offline'; }
  else if (waiting > 0) { tone = 'wait'; label = `${waiting > 99 ? '99+' : waiting} to send`; }
  else if (syncing) { tone = 'busy'; label = 'Syncing'; }
  return { tone, label, waiting, notSent };
}

/** "just now" / "2 min ago" / "3 h ago", or null past a day (show the date). */
export function syncedAgo(iso, now = Date.now()) {
  if (!iso) return null;
  const ms = now - new Date(iso).getTime();
  if (!Number.isFinite(ms)) return null;
  if (ms < 60_000) return 'just now';
  if (ms < 3_600_000) return `${Math.floor(ms / 60_000)} min ago`;
  if (ms < 86_400_000) return `${Math.floor(ms / 3_600_000)} h ago`;
  return null;
}
