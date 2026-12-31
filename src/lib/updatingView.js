/** Words and times for components/UpdatingState.jsx and WebSyncControl.jsx (pure, tested). */
import { syncedAgo } from './offline/syncLabels.js';
import { formatShortDateTime } from './utils.js';

/** "10:12 am" in the shop's way of writing it. */
export function savedTime(ms) {
  if (ms == null) return '';
  try {
    return new Date(ms).toLocaleTimeString('en-IN', { hour: 'numeric', minute: '2-digit', hour12: true }).toLowerCase().replace(/\s+/g, ' ');
  } catch {
    return '';
  }
}

const NOUN = {
  sales: ['sale', 'sales'], 'sales:lean': ['sale', 'sales'], 'sales:nested': ['sale', 'sales'],
  invoices: ['invoice', 'invoices'], clients: ['client', 'clients'], suppliers: ['supplier', 'suppliers'],
  products: ['item', 'items'], inventory_balances: ['stock change', 'stock changes'],
  purchases: ['purchase bill', 'purchase bills'], expenses: ['expense', 'expenses'],
  client_payments: ['payment', 'payments'], supplier_payments: ['payment', 'payments'],
  sales_returns: ['return', 'returns'], purchase_returns: ['return', 'returns'],
};
/** "1 new payment", "3 new sales". */
export function changePhrase(change) {
  if (!change?.count) return '';
  const [one, many] = NOUN[change.key] || NOUN[change.table] || ['change', 'changes'];
  return `${change.count} new ${change.count === 1 ? one : many}`;
}

/** Pure: what the pill says for a status (tested). */
export function pillView(status) {
  const at = savedTime(status?.savedAt);
  if (status?.state === 'updating') {
    return { tone: 'updating', label: 'Updating', small: at ? `saved ${at}` : '',
      title: at ? `You are looking at the copy saved on this computer at ${at}. Getting the latest from the server.` : 'Getting the latest from the server.' };
  }
  if (status?.state === 'stale') {
    return { tone: 'stale', label: 'Not up to date', small: at ? `saved ${at}` : '',
      title: `Could not get the latest${status.error ? ` (${status.error})` : ''}.${at ? ` Showing the copy saved on this computer at ${at}.` : ''}` };
  }
  const phrase = changePhrase(status?.change);
  return { tone: phrase ? 'ok' : 'calm', label: phrase ? `Up to date · ${phrase}` : 'Up to date', small: '', title: 'Showing the latest from the server.' };
}

/** Class for a figure that comes from the saved copy: greyed. */
export const savedFigureClass = (f) => (f?.savedCopy ? '!text-body' : '');


/**
 * Pure: the web top bar's one control in a browser (approved websync boards
 * 02-04): which word, which colour, and what the menu says.
 *
 * Order when two are true: Offline, then Not up to date, then Updating, then
 * Up to date. "Up to date" carries a short phrase for about 3 s after a
 * check found new rows ("2 new sales") or a needs-internet figure filled in
 * again ("cash balance updated"), then goes back to the quiet look.
 *
 *   tone  off    grey   no internet
 *         stale  amber  the check failed; `error` is the server's reason
 *         upd    grey   a saved copy is being confirmed, or Refresh now runs
 *         news   green  up to date, with the phrase
 *         calm   green dot, no fill until hover / focus / open
 *
 * `status` is useReadStatus() (lib/tableStore status), `refill` is
 * useRefillNote(), `busy` is a Refresh now in flight, `failure` the reason a
 * Refresh now failed with (it may come from a page's own figures, which the
 * store does not hold).
 */
export function webSyncView({ online = true, status = null, refill = null, busy = false, failure = null } = {}) {
  const at = savedTime(status?.savedAt);
  const small = at ? `saved ${at}` : '';
  if (!online) return { tone: 'off', word: 'Offline', label: 'Offline', small: '', error: null };
  if (!busy && (failure || status?.state === 'stale')) {
    return { tone: 'stale', word: 'Not up to date', label: 'Not up to date', small, error: failure || status?.error || null };
  }
  if (busy || status?.state === 'updating') return { tone: 'upd', word: 'Updating', label: 'Updating', small, error: null };
  const phrase = refill?.text || changePhrase(status?.change);
  return phrase
    ? { tone: 'news', word: 'Up to date', label: `Up to date · ${phrase}`, small: '', error: null }
    : { tone: 'calm', word: 'Up to date', label: 'Up to date', small: '', error: null };
}

/** The web menu's "Last updated": "10:42 am · 2 min ago"; past a day, the date and time. */
export function lastUpdatedWords(ms, now = Date.now()) {
  if (ms == null) return '';
  const ago = syncedAgo(ms, now);
  return ago ? `${savedTime(ms)} · ${ago}` : formatShortDateTime(new Date(ms).toISOString());
}
