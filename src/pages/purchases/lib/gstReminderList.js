/**
 * The bills behind a GSTR-3B section 4 reminder (board wpgst-06).
 *
 *   gst=none      bills in the period with a line that has no GST recorded
 *                 (the rule get_gstr3b_inward counts, lineHasGst)
 *   gst=nobillno  bills in the period with no supplier bill number
 *
 * When GSTR-3B hands over the server's own bill keys (navigation state), the
 * list is exactly those bills: key = COALESCE(bill_id, id), as the server
 * builds it. Without keys it is worked out here by the same rule.
 */
import { billMissingGst } from '../../../lib/bills';

const MONTHS = ['January', 'February', 'March', 'April', 'May', 'June', 'July', 'August', 'September', 'October', 'November', 'December'];

export const REMINDER_MODES = {
  none: { label: 'No GST recorded' },
  nobillno: { label: 'No supplier bill number' },
};

const lastDay = (y, m) => new Date(Date.UTC(y, m, 0)).getUTCDate();

/** "November 2026" for a whole month, else "1 Nov – 15 Nov 2026". */
export function periodLabel(from, to) {
  const [fy, fm, fd] = String(from || '').split('-').map(Number);
  const [ty, tm, td] = String(to || '').split('-').map(Number);
  if (!fy || !ty) return '';
  if (fy === ty && fm === tm && fd === 1 && td === lastDay(ty, tm)) return `${MONTHS[fm - 1]} ${fy}`;
  const short = (y, m, d, yr) => `${d} ${MONTHS[m - 1].slice(0, 3)}${yr ? ` ${y}` : ''}`;
  return `${short(fy, fm, fd, fy !== ty)} – ${short(ty, tm, td, true)}`;
}

const keysOf = (b) => new Set((b.lines || []).map((l) => l.bill_id || l.id).concat(b.bill_id || [], b.id || []));
const day = (d) => String(d || '').slice(0, 10);

export function reminderBills(bills = [], { mode = 'none', from = '', to = '', billKeys = null } = {}) {
  const keys = Array.isArray(billKeys) && billKeys.length ? new Set(billKeys.map(String)) : null;
  return bills.filter((b) => {
    if (b.state === 'cancelled') return false;
    if (keys) return [...keysOf(b)].some((k) => keys.has(String(k)));
    const d = day(b.date);
    if (from && d < from) return false;
    if (to && d > to) return false;
    if (mode === 'nobillno') return !String(b.bill_no || '').trim();
    return billMissingGst(b.lines || []);
  });
}
