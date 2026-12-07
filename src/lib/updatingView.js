/** Words and times for components/UpdatingState.jsx (pure, tested). */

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

