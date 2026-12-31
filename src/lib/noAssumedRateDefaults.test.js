import { describe, it, expect, vi } from 'vitest';

/**
 * Owner (Dec 2026): no GST rate is assumed. A brand-new manual line or
 * expense starts at 0% (it was 18%); the rate stays visible and editable.
 * A saved rate reopens as itself.
 */
vi.mock('./supabase', () => ({ supabase: {} }));
const { blankDocLine } = await import('./documentTotals.js');
const { blankExpense, formFromExpense } = await import('../components/expenses/ExpenseForm.jsx');
const { emptyLine } = await import('../components/sales/RecurringInvoicesModal.jsx');

describe('new lines start at 0% GST, never 18%', () => {
  it('document builder: a blank manual line', () => {
    expect(blankDocLine(0).taxRate).toBe(0);
    expect(blankDocLine(3)).toMatchObject({ productId: null, name: '', qty: 1, rate: 0, disc: 0, taxRate: 0 });
  });

  it('recurring invoice: a new manual line', () => {
    expect(emptyLine()).toEqual({ name: '', qty: 1, rate: 0, taxRate: 0 });
  });

  it('expense form: a new expense, and one saved without a rate', () => {
    expect(blankExpense().gst_rate).toBe('0');
    expect(formFromExpense({ amount: 100 }).gst_rate).toBe('0');
    expect(formFromExpense({ amount: 100, gst_rate: 0 }).gst_rate).toBe('0');
    expect(formFromExpense({ amount: 100, gst_rate: 12 }).gst_rate).toBe('12');
  });
});
