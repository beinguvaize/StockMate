/**
 * What the shop sold on one day: the Sales page's "Today" line, by the same
 * rule as the Dashboard's Today figure (get_dashboard_kpis.today_sales and
 * the sums under it) and the History tab's Revenue:
 *   - bills that count (reportUtils.isCountableSale), and not deleted;
 *   - on the bill's own business date (`date`, the shop's calendar day), not
 *     on created_at, which is UTC text: a bill made before 5:30 in the
 *     morning in India still reads as the day before there.
 * Sales value only; nothing here is a cost or a profit.
 */
import { isCountableSale } from '../components/reports/reportUtils';
import { inRange, sumInRange } from './dashboardFigures';

export const countsAsSale = (s) => isCountableSale(s) && !s.deleted_at;

export function daySales(sales, day) {
  const range = { start: day, end: day };
  const bills = (sales || []).filter((s) => countsAsSale(s) && inRange(s.date, range));
  const revenue = sumInRange(bills, range, (s) => s.totalAmount);
  return { revenue, count: bills.length, avg: bills.length ? revenue / bills.length : 0 };
}
