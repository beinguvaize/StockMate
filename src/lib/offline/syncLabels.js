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
 * How long a row may wait before the control says so. The app sends 3 s after
 * the last row was queued, and a bill is two or three requests; three bills
 * 2 s apart are sent within this time.
 */
export const SEND_SOON_MS = 8000;

/**
 * The rows a browser queues before it tries the server: a bill's own, and a
 * payment on an invoice. It queues any other row only after a try got no answer.
 */
const QUEUED_FIRST = new Set(['process_sale', 'sales', 'settle_client_payment', 'settle_sale_payment']);

/**
 * Of this shop's rows, those on their way in the ordinary way: queued a moment
 * ago and not tried yet. `until`: when the oldest of them has waited too long
 * (0: none). `desktop`: the desktop app queues every kind of row first.
 */
export function sendingSoon(rows, { desktop = false, now = Date.now() } = {}) {
  const times = (rows || [])
    .filter((r) => (desktop || QUEUED_FIRST.has(r.table)) && !r.attempts && r.status !== 'FAILED')
    .map((r) => Date.parse(r.createdAt))
    .filter((t) => t <= now && now - t < SEND_SOON_MS);
  return { count: times.length, until: times.length ? Math.min(...times) + SEND_SOON_MS : 0 };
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
 *         off    grey    offline, deadline still far (or not known)
 *         wait   amber   N to send
 *         busy   amber   syncing now
 *         quiet  green   synced; no fill until hover / focus / open
 *
 * Offline, the days left are ALWAYS said when they are known (owner, 6 Dec
 * 2026: a shop with no internet must know when to reconnect so the
 * subscription can be checked): grey "Offline, 20 days left" while the
 * deadline is far, amber at GRACE_WARN_DAYS or fewer. Plain "Offline" only
 * when there is no grace window (a browser, or no saved sign-in yet).
 *
 * `sendingSoonCount` (sendingSoon) of the waiting rows were queued a moment ago:
 * online, with nothing else waiting, they do not turn it amber. `waiting` has them.
 *
 * `grace` is useOfflineGrace's window (or null); `graceNear` is the same
 * window when it is close enough to warn about (graceNearlyUp), else null.
 */
export function syncControlView({ online, syncing, pendingCount, failedCount = 0, failedBills = 0, grace = null, graceNear = null, pendingBills = 0, sendingSoonCount = 0 }) {
  const notSent = failedLabel(failedCount, failedBills);
  const waiting = waitingToSend(pendingCount, failedCount);
  const g = grace || graceNear;
  let tone = 'quiet';
  let label = 'Synced';
  if (notSent) { tone = 'bad'; label = notSent; }
  else if (!online && g) { tone = graceNear ? 'grace' : 'off'; label = `Offline, ${daysLeftWords(g.daysLeft)}`; }
  else if (!online) { tone = 'off'; label = 'Offline'; }
  else if (waiting > sendingSoonCount) { tone = 'wait'; label = `${waiting > 99 ? '99+' : waiting} to send`; }
  else if (syncing) { tone = 'busy'; label = 'Syncing'; }
  // Offline with bills kept on this computer: say how many are waiting
  // (POS redesign, 8 Dec: "Offline · 3 bills waiting to send").
  if (!notSent && !online && pendingBills > 0) {
    label += ` · ${pendingBills} bill${pendingBills === 1 ? '' : 's'} waiting to send`;
  }
  return { tone, label, waiting, notSent };
}

/** "1 day left" / "20 days left". */
export function daysLeftWords(n) {
  const d = Math.max(0, Number(n) || 0);
  return `${d} day${d === 1 ? '' : 's'} left`;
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
