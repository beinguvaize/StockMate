import React from 'react';
import { describe, it, expect, vi, afterEach, beforeEach } from 'vitest';
import { renderToStaticMarkup } from 'react-dom/server';
import { MemoryRouter } from 'react-router-dom';

/**
 * The Sales page's "Today" line, the History tab's Revenue and the Dashboard's
 * Today sum are one figure. The real page is rendered on played data.
 */
let sales = [];
const none = () => null;
const any = new Proxy({}, { get: (_t, k) => (k === 'sales' ? sales : /loading/i.test(String(k)) ? false : k === 'currentTenant' || k === 'user' ? {} : /^(is|has|can)/.test(String(k)) ? () => false : [])  });
vi.mock('../../lib/supabase', () => ({ supabase: { rpc: () => Promise.resolve({ data: [], error: null }) } }));
vi.mock('../../context/AuthContext', () => ({ useAuth: () => any }));
vi.mock('../../context/TenantContext', () => ({ useTenant: () => any }));
vi.mock('../../hooks/useSales', () => ({ useSales: () => any }));
vi.mock('../../hooks/useInventory', () => ({ useInventory: () => any }));
vi.mock('../../hooks/usePeople', () => ({ usePeople: () => any }));
vi.mock('../../hooks/useTables', () => ({ useTables: () => any }));
vi.mock('../../hooks/useKOT', () => ({ useKOT: () => any }));
vi.mock('../../context/NotificationContext', () => ({ useNotifications: () => any }));
vi.mock('./components/InvoiceBuilder', () => ({ default: none }));
vi.mock('./components/SalePrintDispatcher', () => ({ default: none }));
vi.mock('./components/SalesReturnForm', () => ({ default: none }));
vi.mock('./components/SalesReturnsList', () => ({ default: none }));
vi.mock('./components/ConvertToInvoiceSheet', () => ({ default: none }));
vi.mock('./components/TablesFloor', () => ({ default: none }));
vi.mock('../../components/sales/TillRefusedBanner', () => ({ default: none }));
vi.mock('../../components/sales/HeldDeliveryBanner', () => ({ default: none }));

globalThis.React = React;
const { default: Sales } = await import('./index.jsx');
const { default: InvoiceList } = await import('./components/InvoiceList.jsx');
const { sumInRange } = await import('../../lib/dashboardFigures');
const { isCountableSale } = await import('../../components/reports/reportUtils');

const text = (el) => renderToStaticMarkup(<MemoryRouter>{el}</MemoryRouter>).replace(/<[^>]+>/g, ' ').replace(/\s+/g, ' ');
const num = (s) => Number(s.replace(/,/g, ''));
const header = () => { const m = text(<Sales />).match(/Today ₹([\d,.]+) (\d+) bills?/); return { revenue: num(m[1]), count: Number(m[2]) }; };
const history = () => num(text(<InvoiceList sales={sales} clients={[]} />).match(/Revenue ₹([\d,.]+)/)[1]);
const dashboard = () => sumInRange(sales.filter(isCountableSale), { start: DAY, end: DAY }, (s) => s.totalAmount);

const DAY = '2026-12-23';
const bill = (id, totalAmount, extra = {}) => ({ id, date: DAY, created_at: `${DAY}T06:00:00+00:00`, totalAmount, paymentStatus: 'PAID', status: 'COMPLETED', items: [], ...extra });

describe('Sales page: Today', () => {
  beforeEach(() => vi.useFakeTimers({ toFake: ['Date'], now: Date.parse('2026-12-23T09:00:00+05:30') }));
  afterEach(() => vi.useRealTimers());

  it('leaves out voided, cancelled and refunded bills', () => {
    sales = [bill('A', 100), bill('B', 250), bill('V', 900, { paymentStatus: 'VOIDED', status: 'VOIDED', voided_at: `${DAY}T07:00:00Z` }),
      bill('W', 40, { status: 'VOIDED' }), bill('C', 70, { paymentStatus: 'CANCELLED' }), bill('R', 30, { paymentStatus: 'REFUNDED' })];
    expect(header()).toEqual({ revenue: 350, count: 2 });
    expect(history()).toBe(350);
    expect(dashboard()).toBe(350);
  });

  it('leaves out a deleted bill', () => {
    sales = [bill('A', 100), bill('D', 500, { deleted_at: `${DAY}T07:00:00Z` })];
    expect(header()).toEqual({ revenue: 100, count: 1 });
    expect(history()).toBe(100);
  });

  it('counts a bill made at 02:00 in India (still yesterday in UTC)', () => {
    sales = [bill('N', 120, { created_at: '2026-12-22T20:30:00+00:00' }), bill('A', 100)];
    expect(header()).toEqual({ revenue: 220, count: 2 });
    expect(history()).toBe(220);
    expect(dashboard()).toBe(220);
  });

  it('a bill dated with a time and zone: counted, and labelled, on its day in India', () => {
    sales = [bill('Z', 75, { date: '2026-12-22T20:30:00Z', created_at: '2026-12-22T20:30:00+00:00' })];
    expect(header()).toEqual({ revenue: 75, count: 1 });
    expect(history()).toBe(75);
    const list = text(<InvoiceList sales={sales} clients={[]} />);
    expect(list).toMatch(/23 Dec|Dec 23/);
    expect(list).not.toMatch(/22 Dec|Dec 22/);
  });

  it("does not count yesterday's bills, or tomorrow's night bill seen from today", () => {
    sales = [bill('Y', 80, { date: '2026-12-22', created_at: '2026-12-22T17:00:00+00:00' }),
      bill('T', 60, { date: '2026-12-24', created_at: '2026-12-23T20:30:00+00:00' })];
    expect(header()).toEqual({ revenue: 0, count: 0 });
    expect(history()).toBe(0);
  });

  it("a bill entered today for another day belongs to that day, as on the Dashboard", () => {
    sales = [bill('B', 90, { date: '2026-12-20' }), bill('A', 100)];
    expect(header()).toEqual({ revenue: 100, count: 1 });
    expect(history()).toBe(100);
    expect(dashboard()).toBe(100);
  });
});
