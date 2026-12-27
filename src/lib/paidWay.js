/**
 * By which method, and on which day, a payment was made; and which of two tries the server has.
 *
 * A payment without an answer is tried again under its own id, and the server takes an id once.
 * When the second try is by another method or date, the one that arrives first counts, and the
 * server answers both alike. So the row is read, and the screen says which one it is.
 */
import { withTimeLimit } from './writeOutcome';
import { paymentRoot } from './bills';
import { fmtDate } from '../pages/purchases/lib/register';

const LABEL = { CASH: 'Cash', BANK: 'Bank', UPI: 'UPI', CHEQUE: 'Cheque', CARD: 'Card', OTHER: 'Other' };
const READ_MS = 5000;

/** { method, date } as it is kept and compared; null when the method is not known. */
export const wayOf = (p) => (p?.method ? { method: String(p.method).toUpperCase(), date: String(p.date || '').slice(0, 10) } : null);
export const sameWay = (a, b) => !!a && !!b && a.method === b.method && a.date === b.date;
export const wayText = (w) => `${LABEL[w.method] || w.method}${w.date ? ` on ${fmtDate(w.date)}` : ''}`;
export const waysText = (ways) => ways.map(wayText).join(' or ');
/** Every way this payment was tried, each once. */
export const addWay = (ways, way) => (!way || (ways || []).some((w) => sameWay(w, way)) ? ways || [] : [...(ways || []), way]);

/** The way the server has for this payment, else null: not read, or not there. */
async function booked(table, id) {
  try {
    const { supabase } = await import('./supabase');
    const { data, error } = await withTimeLimit(supabase.from(table).select('id, payment_method, date, deleted_at').like('id', `${id}%`), READ_MS);
    if (error) throw error;
    // A whole supplier's payment is several rows, all of one method and date.
    const row = (Array.isArray(data) ? data : []).find((r) => !r.deleted_at && (r.id === id || paymentRoot(r.id) === id));
    return wayOf({ method: row?.payment_method, date: row?.date });
  } catch (err) {
    console.error('[payments] could not read by which method a payment is recorded:', err);
    return null;
  }
}
export const supplierPaymentWay = (id) => booked('supplier_payments', id);
export const clientPaymentWay = (id) => booked('client_payments', id);

/** For the question before a second try by another method or date; '' when they are the same. */
export const whichCounts = (ways, now) => {
  const others = (ways || []).filter((w) => !sameWay(w, now));
  if (!now || !others.length) return '';
  return ` The earlier one was ${waysText(others)}, this one is ${wayText(now)}: the one that reaches the server first counts, and you are told which it was.`;
};

/**
 * After a second try that went through: which one the server has. '' when every try was the
 * same and so is the server's. ways: the earlier tries; now: this one; is: the server's, or null.
 */
export const whichCounted = (what, { ways = [], now, is }) => {
  const others = ways.filter((w) => !sameWay(w, now));
  if (!now || (!others.length && (!is || sameWay(is, now)))) return '';
  if (!is) return `${what} is recorded, but it could not be read whether as ${waysText([...others, now])}. Look at it on the supplier's ledger.`;
  if (sameWay(is, now)) return `${what} is recorded as ${wayText(is)}, not as ${waysText(others)}.`;
  return `${what} is recorded as ${wayText(is)}: the earlier one was there first, and ${wayText(now)} was not recorded as well. If the money went that way, change the payment on the supplier's ledger.`;
};
