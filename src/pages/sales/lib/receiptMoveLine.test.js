import { describe, it, expect } from 'vitest';
import { receiptMoveLine, ownReducedLine, receiptFilledLine } from './receiptMoveLine';

// edit_sale's answers from supabase/tests/receipt_money_respreads_test.sql (made-up figures).
describe('receipt money moved by an edit (20270233)', () => {
  it('all of it to the advance', () => {
    const a = { receipt_before: 500, receipt_after: 50, receipt_moved: 450, moved_to: [], advance_change: 450 };
    expect(receiptMoveLine(a, { clientName: 'Client One' }))
      .toBe("₹450 of client receipt money no longer fits this bill: it is now Client One's advance.");
  });
  it('to another open bill and the rest to the advance', () => {
    const a = { receipt_moved: 450, moved_to: [{ sale_id: 'SAL-0007', amount: 400 }], advance_change: 50 };
    expect(receiptMoveLine(a, { clientName: 'Client One' }))
      .toBe("₹450 of client receipt money no longer fits this bill: ₹400 went to Bill #0007 and ₹50 is now Client One's advance.");
  });
  it('all of it to one other bill', () => {
    const a = { receipt_moved: '200.00', moved_to: [{ sale_id: 'SAL-A2', amount: '200.00' }], advance_change: '0.00' };
    expect(receiptMoveLine(a, {})).toBe('₹200 of client receipt money no longer fits this bill: it went to Bill #A2.');
  });
  it('nothing moved, a replayed edit, or no answer (older server): no line', () => {
    expect(receiptMoveLine({ receipt_moved: '0.00', moved_to: [], advance_change: '0.00' })).toBe(null);
    expect(receiptMoveLine(null)).toBe(null);
    expect(receiptMoveLine(undefined)).toBe(null);
  });
  it('no client name: says "the client"', () => {
    expect(receiptMoveLine({ receipt_moved: 20, moved_to: [], advance_change: 20 }))
      .toBe("₹20 of client receipt money no longer fits this bill: it is now the client's advance.");
  });
});

describe('till money cut by an edit (own_reduced, 20270233)', () => {
  it('own 300 on a bill cut to 250: 50 back', () => {
    expect(ownReducedLine({ own_reduced: '50.00' })).toBe('₹50 goes back to the customer.');
  });
  it('nothing cut, no figure, no answer: no line', () => {
    expect(ownReducedLine({ own_reduced: '0.00' })).toBeNull();
    expect(ownReducedLine({ own_reduced: null })).toBeNull();
    expect(ownReducedLine(null)).toBeNull();
  });
});

describe('receipt money filled the bill past the typed paid (receipt_filled, 20270233)', () => {
  it('r09: 50 filled', () => {
    expect(receiptFilledLine({ receipt_filled: '50.00' }, { clientName: 'Client One' }))
      .toBe("₹50 of Client One's receipt money was put on this bill.");
  });
  it('nothing filled, no paid typed, no answer: no line', () => {
    expect(receiptFilledLine({ receipt_filled: '0.00' })).toBeNull();
    expect(receiptFilledLine({ receipt_filled: null })).toBeNull();
    expect(receiptFilledLine(null)).toBeNull();
  });
});
