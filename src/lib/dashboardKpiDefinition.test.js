import { describe, it, expect } from 'vitest';
import { isCountableSale } from '../components/reports/reportUtils';
import { sumInRange, ymdOf } from './dashboardFigures';
import { needsRestock, isLowStock } from './stockLevels';
import { isStocked } from './productTypes';
import { activeRoutesOf } from './vehiclesView';

/**
 * The web half of supabase/tests/dashboard_kpis_definition_test.sql: the SAME
 * rows, run through the rules the Dashboard and its lists use, must give the
 * SAME numbers get_dashboard_kpis returns on dev (the SQL test's PASS line).
 * If either side's rule moves, one of the two tests goes red.
 */
const D = '2026-12-30';
const TODAY = { start: D, end: D };
const now = '2026-12-30T05:00:00Z';

const sales = [
  { id: 'S1',  date: D,                           totalAmount: 100,   paymentStatus: 'PAID',     status: 'COMPLETED' },
  { id: 'S2',  date: D,                           totalAmount: 1000,  paymentStatus: 'PAID',     status: 'COMPLETED', voided_at: now },
  { id: 'S3',  date: D,                           totalAmount: 2000,  paymentStatus: 'PAID',     status: 'COMPLETED', deleted_at: now },
  { id: 'S4',  date: D,                           totalAmount: 4000,  paymentStatus: 'PAID',     status: 'CANCELLED' },
  { id: 'S5',  date: D,                           totalAmount: 8000,  paymentStatus: 'refunded', status: 'COMPLETED' },
  { id: 'S6',  date: D,                           totalAmount: 16000, paymentStatus: 'PAID',     status: 'FAILED' },
  { id: 'S7',  date: '2026-12-29T19:00:00.000Z',  totalAmount: 10,    paymentStatus: 'PENDING',  status: 'COMPLETED' },
  { id: 'S8',  date: '2026-12-30T18:00:00.000Z',  totalAmount: 20,    paymentStatus: 'PENDING',  status: 'COMPLETED' },
  { id: 'S9',  date: '2026-12-30T18:31:00.000Z',  totalAmount: 40000, paymentStatus: 'PAID',     status: 'COMPLETED' },
  { id: 'S10', date: '2026-12-29',                totalAmount: 80000, paymentStatus: 'PAID',     status: 'COMPLETED' },
  { id: 'S11', date: '2026-12-30T10:00:00+05:30', totalAmount: 5,     paymentStatus: 'PENDING',  status: 'COMPLETED' },
  { id: 'S12', date: '2026-12-30 09:00:00',       totalAmount: 7,     paymentStatus: 'PENDING',  status: 'COMPLETED' },
];
const expenses = [
  { id: 'E1', date: D, amount: 30 }, { id: 'E2', date: D, amount: 300, deleted_at: now },
  { id: 'E3', date: '2026-12-29T19:00:00.000Z', amount: 3 }, { id: 'E4', date: '2026-12-29', amount: 3000 },
];
const purchases = [
  { id: 'P1', date: D, total_amount: 50, status: 'RECEIVED' },
  { id: 'P2', date: D, total_amount: 500, status: 'RECEIVED', deleted_at: now },
  { id: 'P3', date: D, total_amount: 5, status: 'CANCELLED' },
];
const products = [
  { id: 'A', product_type: 'STANDARD', stock: 5 },
  { id: 'B', product_type: 'STANDARD', stock: 0, lowStockThreshold: 3 },
  { id: 'C', product_type: 'STANDARD', stock: 50, lowStockThreshold: 20 },
  { id: 'D', product_type: 'STANDARD', stock: 2, lowStockThreshold: 5 },
  { id: 'E', product_type: 'SERVICE', stock: 0 },
  { id: 'F', product_type: 'RAW', stock: 1 },
  { id: 'G', product_type: 'STANDARD', stock: 1, deleted_at: now },
  { id: 'H', product_type: '', stock: 11 },
  { id: 'I', product_type: 'STANDARD', stock: 12, min_stock: 12 },
  { id: 'J', product_type: 'STANDARD', stock: 10, lowStockThreshold: 4, min_stock: 50 },
];
const balances = [
  { product_id: 'C', quantity: 8 }, { product_id: 'C', quantity: 7 },
  { product_id: 'D', quantity: 30 }, { product_id: 'D', quantity: 0 },
];
const routes = [
  { id: 'R1', status: 'ACTIVE' }, { id: 'R2', status: 'IN_TRANSIT' },
  { id: 'R3', status: 'COMPLETED' }, { id: 'R4', status: 'ACTIVE', deleted_at: now },
];

// What each hook hands the page: the lists are read with deleted_at IS NULL.
const live = (rows) => rows.filter((r) => !r.deleted_at);

describe('the web lists give the numbers get_dashboard_kpis gives (same rows)', () => {
  it('today: sales, expenses, purchases', () => {
    expect(sumInRange(live(sales).filter(isCountableSale), TODAY, (s) => s.totalAmount)).toBe(142);
    expect(sumInRange(live(expenses), TODAY, (e) => e.amount)).toBe(33);
    expect(sumInRange(live(purchases), TODAY, (p) => p.total_amount)).toBe(55);
  });

  it('the 00:30 and 23:30 IST bills land on the 30th; 00:01 on the 31st does not', () => {
    expect(ymdOf('2026-12-29T19:00:00.000Z', 'Asia/Kolkata')).toBe(D);
    expect(ymdOf('2026-12-30T18:00:00.000Z', 'Asia/Kolkata')).toBe(D);
    expect(ymdOf('2026-12-30T18:31:00.000Z', 'Asia/Kolkata')).toBe('2026-12-31');
    expect(ymdOf('2026-12-30 09:00:00')).toBe(D);       // no zone: the shop's own clock
    expect(ymdOf('2026-12-30')).toBe(D);
  });

  it('products, low stock (Dashboard and Inventory rules), running trips', () => {
    const prods = live(products);
    expect(prods).toHaveLength(9);
    const qty = (p) => {
      const b = balances.filter((x) => x.product_id === p.id);
      return b.length ? b.reduce((s, x) => s + x.quantity, 0) : (p.stock ?? 0);
    };
    expect(prods.filter((p) => isStocked(p) && needsRestock(p, qty(p))).map((p) => p.id)).toEqual(['A', 'B', 'C', 'I']);
    expect(prods.filter((p) => isLowStock(p, p.stock)).map((p) => p.id)).toEqual(['A', 'D', 'I']);
    expect(activeRoutesOf(live(routes))).toHaveLength(2);
  });
});
