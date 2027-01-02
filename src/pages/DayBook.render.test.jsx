import React from 'react';
import { describe, it, expect, vi, beforeEach } from 'vitest';
import { renderToStaticMarkup } from 'react-dom/server';
import { MemoryRouter } from 'react-router-dom';
import { todayISOInAppTZ } from '../lib/utils';

/**
 * Smoke test: the Day Book renders its states with every data hook stubbed.
 * The figures are tested in lib/dayBookView; this catches a broken page.
 */
const state = {};
vi.mock('../lib/supabase', () => ({ supabase: { from: () => ({ select: () => ({ eq: () => ({ gte: () => ({ lte: () => ({ order: () => ({ limit: async () => ({ data: [] }) }) }) }) }) }) }) } }));
vi.mock('../context/AuthContext', () => ({ useAuth: () => ({ hasPermission: (m, a) => (typeof state.canEdit === 'function' ? state.canEdit(m, a) : state.canEdit), currentUser: { id: 'u1' } }) }));
vi.mock('../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: 't1', businessProfile: { currencySymbol: '₹', name: 'Sample Shop' } }) }));
vi.mock('../context/NotificationContext', () => ({ useNotifications: () => ({ addNotification() {} }) }));
vi.mock('../hooks/useInventory', () => ({ useInventory: () => ({ inventoryLocations: state.stores }) }));
vi.mock('../hooks/useDayBookData', () => ({ useDayBookData: () => state.data }));

globalThis.React = React;
const { default: DayBook } = await import('./DayBook.jsx');

const today = todayISOInAppTZ();
const data = (over = {}) => {
  const dayBook = over.dayBook || [];
  return {
    sales: [{ id: 's1', date: today, totalAmount: 1240, paidAmount: 1240, paymentStatus: 'PAID', paymentMethod: 'CASH', created_at: `${today}T09:12:00+05:30`, items: [{ name: 'Flour' }] }],
    expenses: [{ id: 'e1', date: today, amount: 340, payment_method: 'CASH', category: 'Tea and snacks', created_at: `${today}T18:55:00+05:30` }],
    clientPayments: [], purchases: [], supplierPayments: [],
    saleReceipts: [{ id: 't1', date: today, direction: 'IN', amount: 1240, mode: 'CASH', ref_type: 'SALE' }],
    dayBook, loading: false, refetch() {}, saveDayBook: async () => ({ error: null }),
    getDayBookForDate: (d) => dayBook.find((r) => r.date === d),
    ...over,
  };
};
const html = () => renderToStaticMarkup(<MemoryRouter><DayBook /></MemoryRouter>);

describe('Day Book page', () => {
  beforeEach(() => { state.canEdit = true; state.stores = []; state.data = data(); });

  it('shows an open day with its figures and the close button', () => {
    state.data = data({ dayBook: [{ id: 'DB-1', date: today, opening_balance: 1000 }] });
    const out = html();
    expect(out).toContain('Transaction Log');
    expect(out).toContain('Sale (Walk-in)');
    expect(out).toContain('+₹1,240.00');
    expect(out).toContain('−₹340.00');
    expect(out).toContain('₹1,900.00');            // 1000 + 1240 − 340
    expect(out).toContain('Close &amp; Lock Day');
    expect(out).toContain('Bank Reconciliation');
    expect(out).not.toContain('Opening not set');
  });

  it('says "Voided" on the line of a voided bill that still has cash in the book', () => {
    expect(html()).not.toContain('Voided');
    const base = data();
    state.data = data({
      sales: [{ ...base.sales[0], paymentStatus: 'VOIDED' }],
      saleReceipts: [{ ...base.saleReceipts[0], ref_id: 's1' }],
    });
    const out = html();
    expect(out).toContain('Voided');
    expect(out).toContain('+₹1,240.00');
  });

  it('a day that could not be read says so and cannot be closed', () => {
    const dayBook = [{ id: 'DB-1', date: today, opening_balance: 1000 }];
    state.data = data({ dayBook, unread: true, sales: [], expenses: [], saleReceipts: [] });
    const out = html();
    expect(out).toContain('Could not read this day');
    expect(out).toContain('Try again');
    expect(out).not.toContain('Close &amp; Lock Day');
    expect(out).not.toContain('Save Opening Balance');
    expect(out).toMatch(/disabled=""[^>]*>(<svg.*?<\/svg>)? ?Report</);
  });

  it('marks a day nobody opened', () => {
    const out = html();
    expect(out).toContain('Opening not set');
    expect(out).not.toContain('Close &amp; Lock Day');
  });

  it('shows a closed day read-only', () => {
    state.data = data({ dayBook: [{ id: 'DB-1', date: today, opening_balance: 1000, is_closed: true, physical_cash: 1900, variance: 0, closed_at: `${today}T16:12:00Z` }] });
    const out = html();
    expect(out).toContain('Day Closed &amp; Locked');
    expect(out).toContain('Counted');
    expect(out).not.toContain('Save Opening Balance');
  });

  // Closed at 11,079.50 with 12,000 counted; a bill of 129.80 of the day came later.
  const closedDay = (more) => data({
    dayBook: [{ id: 'DB-1', date: today, opening_balance: 11079.5, closing_balance: 11079.5, is_closed: true, physical_cash: 12000, variance: 920.5, closed_at: `${today}T16:12:00Z`, ...more }],
    sales: [{ id: 's9', date: today, totalAmount: 129.8, paidAmount: 129.8, paymentStatus: 'PAID', paymentMethod: 'CASH', created_at: `${today}T10:00:00Z`, items: [] }],
    saleReceipts: [{ id: 't9', date: today, direction: 'IN', amount: 129.8, mode: 'CASH', ref_type: 'SALE', ref_id: 's9' }],
    clientPayments: [], expenses: [], purchases: [], purchaseMoney: [], supplierPayments: [],
  });
  it('a closed day shows the difference that was saved, and the closing then', () => {
    state.data = closedDay({ cash_book_total: 5000 });
    const out = html();
    expect(out).toContain('+₹920.50');
    expect(out).not.toContain('790.70');
    expect(out).toMatch(/<\/svg> Saved</);
    expect(out).toContain('Book balance was ₹11,079.50 when this day was closed');
  });
  it('closed before 20270316: the count against the book now, not called saved', () => {
    state.data = closedDay({ cash_book_total: null });
    const out = html();
    expect(out).toContain('+₹790.70');
    expect(out).not.toMatch(/<\/svg> Saved</);
    expect(out).toContain('Book balance was ₹11,079.50 when this day was closed');
  });

  it('is view-only without the Day Book edit permission', () => {
    state.canEdit = false;
    state.data = data({ dayBook: [{ id: 'DB-1', date: today, opening_balance: 1000 }] });
    const out = html();
    expect(out).toContain('View-only');
    expect(out).not.toContain('Save Opening Balance');
    expect(out).not.toContain('Close &amp; Lock Day');
    expect(out).not.toContain('Import CSV');
    expect(out).not.toContain('Auto-match');
  });

  it('asks for the daybook edit permission, not finance', () => {
    const asked = [];
    state.canEdit = (m, a) => { asked.push(`${m}:${a}`); return true; };
    html();
    expect(asked).toContain('daybook:edit');
    expect(asked).not.toContain('finance:edit');
  });

  it('offers the store picker only with more than one store', () => {
    expect(html()).not.toContain('All Stores');
    state.stores = [{ id: 'L1', name: 'Main store' }, { id: 'L2', name: 'Branch' }];
    expect(html()).toContain('All Stores');
  });
});
