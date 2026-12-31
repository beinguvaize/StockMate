import { describe, it, expect } from 'vitest';
import { notSent } from '../../../lib/paymentOnTheWay';
import { savedBillLines, billEditPaymentSlices, billPaymentFailure } from './billEditPayment';

// A bill with one saved line (500, 200 paid) and one line added in the edit.
const original = [{ id: 'PUR-A', total_amount: 500, paid_amount: 200, supplier_id: 'S1' }];
const form = [
  { id: 'PUR-A', total_amount: 500 },
  { id: null, total_amount: 300 },
];

describe('edit-bill "Pay now" goes to the saved lines', () => {
  it('an added line is paid under the id it was saved with, never null', () => {
    const lines = savedBillLines(form, original, ['PUR-NEW']);
    expect(lines.map((l) => [l.id, l.total_amount, l.paid_amount])).toEqual([
      ['PUR-A', 500, 200], ['PUR-NEW', 300, 0],
    ]);
    const slices = billEditPaymentSlices(form, original, ['PUR-NEW'], 450);
    expect(slices).toEqual([{ purchaseId: 'PUR-A', amount: 300 }, { purchaseId: 'PUR-NEW', amount: 150 }]);
    expect(slices.every((s) => s.purchaseId)).toBe(true);
  });
  it('an added line that did not save is skipped', () => {
    expect(billEditPaymentSlices(form, original, [], 450)).toEqual([{ purchaseId: 'PUR-A', amount: 300 }]);
  });
  it('the edited total is what a kept line owes', () => {
    const slices = billEditPaymentSlices([{ id: 'PUR-A', total_amount: 600 }], original, [], 1000);
    expect(slices).toEqual([{ purchaseId: 'PUR-A', amount: 400 }]);
  });
  it('several added lines keep their order', () => {
    const f = [{ id: null, total_amount: 100 }, { id: null, total_amount: 100 }];
    expect(billEditPaymentSlices(f, [], ['N1', 'N2'], 150)).toEqual([
      { purchaseId: 'N1', amount: 100 }, { purchaseId: 'N2', amount: 50 },
    ]);
  });
});

describe('a failed payment says what is true', () => {
  it('the server refused: its reason, and the bill is still saved', () => {
    const f = billPaymentFailure({ message: 'amount exceeds what is due', code: 'P0001' }, { done: 0, amount: 450 });
    expect(f.maySaved).toBe(false);
    expect(f.text).toMatch(/^The bill saved\. The payment was not recorded\./);
    expect(f.text).toContain('amount exceeds what is due');
    expect(f.text).not.toMatch(/nothing was changed/i);
  });
  it('stopped on this computer: its own words, and the server is not named', () => {
    const f = billPaymentFailure(notSent('₹300.00 is already covered by a waiting payment').error, { amount: 300 });
    expect(f).toMatchObject({ maySaved: false, text: expect.stringMatching(/The payment was not recorded\. Nothing was sent: ₹300\.00 is already covered/) });
    expect(f.text).not.toMatch(/server/i);
  });
  it('a dropped connection: never "Not saved", may have been recorded, re-read', () => {
    const f = billPaymentFailure(new TypeError('Failed to fetch'), { done: 300, amount: 450 });
    expect(f.maySaved).toBe(true);
    expect(f.text).not.toMatch(/not saved|not recorded/i);
    expect(f.text).toMatch(/may have been recorded/);
    expect(f.text).toMatch(/read again/);
    expect(f.text).toContain('300');
  });
});
