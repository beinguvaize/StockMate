import React from 'react';
import { describe, it, expect, vi } from 'vitest';
import { renderToStaticMarkup } from 'react-dom/server';

vi.mock('../../lib/supabase', () => ({ supabase: { from: () => ({}) }, restInsert: vi.fn(), restUpdate: vi.fn() }));
vi.mock('../ui/Dialog', () => ({ default: ({ children }) => <div>{children}</div> }));
globalThis.React = React;
const { PayEmiDialog } = await import('./AccountDialogs');

// The amount starts as the EMI, so a last month that owes less than one is the case to see.
const text = (outstanding) => renderToStaticMarkup(
  <PayEmiDialog loan={{ id: 'L', name: 'Van loan', loan_rate: 12 }} accounts={[{ id: 'B', type: 'BANK', name: 'Bank' }]}
    stats={{ emi: 5000, outstanding, paid: 11, total: 12, interestPaid: 900 }} onClose={() => {}} onSave={() => {}} />,
).replace(/<[^>]+>/g, ' ').replace(/\s+/g, ' ');

describe('the Pay button on a loan payment', () => {
  it('names what will be taken when the loan owes less than the amount', () => {
    expect(text(1000)).toContain('Pay ₹1,010.00');
    expect(text(1000)).toContain('Interest ₹10.00 · Principal ₹1,000.00');
  });

  it('a normal amount is as before', () => {
    expect(text(50000)).toContain('Pay ₹5,000.00');
    expect(text(50000)).toContain('Interest ₹500.00 · Principal ₹4,500.00');
  });
});

// Below the month's interest the loan grows by what is left unpaid, and the page says so.
describe('a payment smaller than the interest', () => {
  // 75,000 at 13% is 813 of interest a month. The dialog opens with `emi` as the amount.
  const typed = (emi) => renderToStaticMarkup(
    <PayEmiDialog loan={{ id: 'L', name: 'Van loan', loan_rate: 13 }} accounts={[{ id: 'B', type: 'BANK', name: 'Bank' }]}
      stats={{ emi, outstanding: 75000, paid: 0, total: 12, interestPaid: 0 }} onClose={() => {}} onSave={() => {}} />,
  ).replace(/<[^>]+>/g, ' ').replace(/\s+/g, ' ');

  it('says by how much the balance goes up', () => {
    expect(typed(500)).toContain('Interest ₹813.00 · Principal ₹0.00');
    expect(typed(500)).toContain('the balance will go up by ₹313.00');
    expect(typed(812)).toContain('the balance will go up by ₹1.00');
  });

  it('says nothing at exactly the interest, above it, at 0 or with nothing typed', () => {
    for (const amount of [813, 814, 6699, 0, '']) expect(typed(amount)).not.toContain('go up');
  });
});
