import { describe, it, expect } from 'vitest';
import {
  REFUND_METHODS, REFUND_HINTS, refundMethodLabel, refundMethodPhrase, startingMethod, refundAmountProblem, overLimit,
  owingBillNames, refundBreakdown, refundFinePrint, settleState, returnButtonLabel, hintOf, refundFailure,
  refundIdForReturn, refundTitle, refundToastText, advanceAfter, refusalWords, deleteRefundLines, refundSlipText,
} from './clientRefund';

/**
 * Cash return and refund, the screen rules (mockup cash-refund.html, Web 1-6
 * and the notes). These are the rules the phone mirrors.
 */
const err = (message, hint) => Object.assign(new Error(message), hint ? { hint } : {});

describe('methods', () => {
  it('are Cash, Bank, UPI only (no cheque, no card), in the boards\' order', () => {
    expect(REFUND_METHODS.map(([c]) => c)).toEqual(['CASH', 'BANK', 'UPI']);
  });
  it('read as words and inside a sentence', () => {
    expect(refundMethodLabel('UPI')).toBe('UPI');
    expect(refundMethodLabel('cash')).toBe('Cash');
    expect(refundMethodPhrase('CASH')).toBe('in cash');
    expect(refundMethodPhrase('UPI')).toBe('by UPI');
    expect(refundMethodPhrase('BANK')).toBe('by bank');
  });
  it('a walk-in starts on how the bill was paid (Web 6), anything else on Cash', () => {
    expect(startingMethod({ paymentMethod: 'UPI' })).toBe('UPI');
    expect(startingMethod({ paymentMethod: 'BANK' })).toBe('BANK');
    expect(startingMethod({ paymentMethod: 'NEFT' })).toBe('BANK');
    expect(startingMethod({ paymentMethod: 'CASH' })).toBe('CASH');
    expect(startingMethod({ paymentMethod: 'CARD' })).toBe('CASH');
    expect(startingMethod({ paymentMethod: 'CREDIT' })).toBe('CASH');
    expect(startingMethod({})).toBe('CASH');
  });
});

describe('settle section state (the server decides the most; the screen only shows it)', () => {
  const base = { online: true, canRefund: true, value: 1180 };
  it('paid bill: both cards', () => {
    expect(settleState({ ...base, limit: 1180, salePaid: 5600 }).mode).toBe('choice');
  });
  it('client owes elsewhere (Web 1): still both cards, the most is lower', () => {
    expect(settleState({ ...base, limit: 760, salePaid: 5600 }).mode).toBe('choice');
  });
  it('bill never paid (Phone 3): one fixed result, no money-back choice, one-line reason', () => {
    const s = settleState({ ...base, value: 640, limit: 0, salePaid: 0 });
    expect(s.mode).toBe('owes');
    expect(s.reason).toBe('No money to give back: this bill has not been paid yet.');
  });
  it('paid bill but they owe more elsewhere: the same, with why', () => {
    const s = settleState({ ...base, limit: 0, salePaid: 1180 });
    expect(s.mode).toBe('owes');
    expect(s.reason).toMatch(/still owe more than this return/);
  });
  it('partly paid bill (Phone 6): both cards when something can go back', () => {
    expect(settleState({ ...base, value: 1000, limit: 200, salePaid: 1200 }).mode).toBe('choice');
  });
  it('offline: only Keep as credit, with a plain line why', () => {
    const s = settleState({ ...base, online: false, limit: 760 });
    expect(s.mode).toBe('credit');
    expect(s.reason).toMatch(/needs a connection/);
  });
  it('the limit could not be read: only Keep as credit, the reason, and Try again', () => {
    const s = settleState({ ...base, limitError: 'Failed to fetch' });
    expect(s).toMatchObject({ mode: 'credit', retry: true });
    expect(s.reason).toMatch(/Failed to fetch/);
  });
  it('a login without the right: only Keep as credit', () => {
    expect(settleState({ ...base, canRefund: false, limit: 760 }).mode).toBe('credit');
  });
  it('waits while the server is asked; nothing before there is a value', () => {
    expect(settleState({ ...base, limit: null }).mode).toBe('checking');
    expect(settleState({ ...base, canRefund: null, limit: 760 }).mode).toBe('checking');
    expect(settleState({ ...base, value: 0 }).mode).toBe('nothing');
  });
});

describe('the amount', () => {
  it('more than the most is refused inline, in the boards\' words', () => {
    expect(refundAmountProblem('1000', 860)).toBe('Only ₹860 can go back. Lower the amount.');
    expect(refundAmountProblem('1600', 1500, '₹', { kind: 'credit' })).toBe('Only ₹1,500.00 is held.');
    expect(overLimit('1000', 860)).toBe(true);
    expect(overLimit('860', 860)).toBe(false);
  });
  it('₹0 is Keep as credit, not a refund', () => {
    expect(refundAmountProblem('0', 860)).toMatch(/choose Keep as credit/);
    expect(refundAmountProblem('', 860)).toMatch(/above zero/);
  });
  it('within the most is fine', () => {
    expect(refundAmountProblem('500', 660)).toBe('');
  });
});

describe('the breakdown (Web 1, Phone 2, Phone 6)', () => {
  it('Web 1: paid bill, owes on another bill, all of the most back by UPI', () => {
    const lines = refundBreakdown({ value: 1180, limit: 760, amount: '760', method: 'UPI', owingOn: ['INV-0388'] });
    expect(lines.map((l) => [l.label, l.amount])).toEqual([
      ['This return', 1180],
      ['First clears what they still owe on INV-0388', -420],
      ['Paid back now by UPI', 760],
    ]);
  });
  it('Phone 2: part back, the rest stays as credit', () => {
    const lines = refundBreakdown({ value: 860, limit: 660, amount: '500', method: 'UPI', owingOn: ['INV-0398'] });
    expect(lines.map((l) => [l.key, l.amount])).toEqual([['value', 860], ['cleared', -200], ['back', 500], ['rest', 160]]);
    expect(lines.find((l) => l.key === 'rest').label).toBe('Stays as credit on their account');
  });
  it('full refund of a paid bill: no cleared line', () => {
    const lines = refundBreakdown({ value: 860, limit: 860, amount: '860', method: 'CASH' });
    expect(lines.map((l) => l.label)).toEqual(['This return', 'Paid back now in cash']);
  });
  it('Phone 6: partly paid bill clears its own debt first', () => {
    const lines = refundBreakdown({ value: 1000, limit: 200, amount: '200', method: 'CASH', owingOn: ['INV-0420'] });
    expect(lines[1]).toMatchObject({ label: 'First clears what they still owe on INV-0420', amount: -800 });
  });
  it('money out is slate ("out"), never green', () => {
    const lines = refundBreakdown({ value: 860, limit: 860, amount: '860', method: 'CASH' });
    expect(lines.find((l) => l.key === 'back').tone).toBe('out');
  });
  it('fine print only when nothing stays as credit', () => {
    expect(refundFinePrint({ limit: 760, amount: '760' })).toBe('Nothing stays as credit. Lower the amount and the rest stays on their account.');
    expect(refundFinePrint({ limit: 760, amount: '500' })).toBe('');
  });
  it('names the bills still owing, its own first (display only)', () => {
    const sales = [
      { id: 'S-OLD', shopId: 'C1', totalAmount: 500, paidAmount: 0, date: '2026-11-01' },
      { id: 'S-THIS', shopId: 'C1', totalAmount: 2000, paidAmount: 1200, date: '2026-12-05' },
      { id: 'S-PAID', shopId: 'C1', totalAmount: 100, paidAmount: 100 },
      { id: 'S-VOID', shopId: 'C1', totalAmount: 100, paidAmount: 0, voided_at: 'x' },
      { id: 'S-OTHER', shopId: 'C2', totalAmount: 100, paidAmount: 0 },
    ];
    expect(owingBillNames({ sale: sales[1], sales, clientId: 'C1', billName: (s) => s.id })).toEqual(['S-THIS', 'S-OLD']);
    expect(owingBillNames({ sale: sales[1], sales, clientId: null, billName: (s) => s.id })).toEqual([]);
  });
});

describe('the button', () => {
  it('Keep as credit: today\'s words with the value', () => {
    expect(returnButtonLabel({ value: 1180, giveBack: false })).toBe('Process return · ₹1,180');
  });
  it('money back: carries the amount', () => {
    expect(returnButtonLabel({ value: 1180, giveBack: true, amount: '760' })).toBe('Process return and pay ₹760');
    expect(returnButtonLabel({ value: 420, giveBack: true, amount: 420 })).toBe('Process return and pay ₹420');
  });
  it('busy', () => {
    expect(returnButtonLabel({ busy: true, value: 1, giveBack: true, amount: 1 })).toBe('Processing');
  });
});

describe('error mapping (HINT codes)', () => {
  it('reads the hint from restRpc (err.hint) and supabase-js ({ hint })', () => {
    expect(hintOf(err('x', 'REFUND_AMOUNT'))).toBe('REFUND_AMOUNT');
    expect(hintOf({ message: 'x', hint: 'REFUND_METHOD' })).toBe('REFUND_METHOD');
    expect(hintOf(new Error('x'))).toBe(null);
  });
  it('RETURN_HAS_REFUND opens the Web 5 dialog', () => {
    expect(refundFailure(err('Money was paid back on this return.', 'RETURN_HAS_REFUND')).kind).toBe('hasRefund');
  });
  it('over the credit / over the return: the inline red line, in the server\'s words', () => {
    for (const h of ['REFUND_OVER_CREDIT', 'REFUND_OVER_RETURN']) {
      const f = refundFailure(err('Only Rs 760.00 can be paid back: that is the credit this customer holds.', h));
      expect(f).toEqual({ kind: 'overLimit', hint: h, message: 'Only Rs 760.00 can be paid back: that is the credit this customer holds.' });
    }
  });
  it('every other code is a refusal shown in the server\'s own words', () => {
    const others = REFUND_HINTS.filter((h) => !['RETURN_HAS_REFUND', 'REFUND_OVER_CREDIT', 'REFUND_OVER_RETURN'].includes(h));
    expect(others).toHaveLength(12);
    for (const h of others) {
      const f = refundFailure(err(`server words for ${h}`, h));
      expect(f).toEqual({ kind: 'refused', hint: h, message: `server words for ${h}` });
    }
  });
  it('a dropped connection is unconfirmed, never "Not saved"', () => {
    const f = refundFailure(new TypeError('Failed to fetch'));
    expect(f.kind).toBe('unconfirmed');
    expect(refundFailure(new Error('Request timed out. Check your connection.')).kind).toBe('unconfirmed');
  });
  it('a refusal with no words still says something', () => {
    expect(refundFailure({}).message).toBe('The server refused it and gave no reason.');
  });
});

describe('words around a recorded refund', () => {
  const r = { id: 'RFD-1', amount: 1500, method: 'CASH', date: '2026-12-13', client_id: 'C1' };
  it('the return\'s refund id is the server\'s', () => {
    expect(refundIdForReturn('CRN-ABC')).toBe('RFD-CRN-ABC');
    expect(refundIdForReturn(null)).toBe(null);
  });
  it('statement / menu title and the toast', () => {
    expect(refundTitle(r)).toBe('Refund paid ₹1,500 · Cash');
    expect(refundToastText({ amount: 1500, method: 'CASH', name: 'Lakshmi Bakery' })).toBe('₹1,500 in cash to Lakshmi Bakery.');
  });
  it('Pay back credit: advance after this', () => {
    expect(advanceAfter(1500, '1500')).toBe('none · settled');
    expect(advanceAfter(1500, '1000')).toBe('₹500.00');
    expect(advanceAfter(1500, '')).toBe('₹1,500.00');
  });
  it('Web 5: owner gets the action words, staff the plain refusal', () => {
    const f = { refund: { amount: 760, method: 'UPI', date: '13 Dec' }, saleRef: 'A41F', clientName: 'Sri Durga Stores' };
    const owner = refusalWords({ ...f, what: 'void', isOwner: true });
    expect(owner.title).toBe('Sale #A41F has a refund');
    expect(owner.body).toBe('₹760 was paid back by UPI to Sri Durga Stores on 13 Dec, with a return from this bill. A bill with a refund cannot be voided while the refund stands.');
    expect(owner.fine).toBe('After the refund is deleted, Void bill works as today.');
    const staff = refusalWords({ ...f, what: 'undo', isOwner: false });
    expect(staff.title).toBe('This return has a refund');
    expect(staff.fine).toBe('Ask the owner to delete the refund.');
  });
  it('Web 4: what moves when a refund is deleted', () => {
    const lines = deleteRefundLines(r, 'Lakshmi Bakery', '₹', () => '13 Dec');
    expect(lines.map((l) => l.text)).toEqual([
      'The ₹1,500 cash out entry on 13 Dec comes off the cash book.',
      'Lakshmi Bakery has ₹1,500.00 in advance with you again.',
      'A refund cannot be changed. To pay back a different amount, enter it again with Pay back credit.',
    ]);
    // a walk-in refund gives no one credit back
    expect(deleteRefundLines({ ...r, client_id: null }, '', '₹', () => '').map((l) => l.key)).toEqual(['book', 'rule']);
  });
  it('slip text for Share slip', () => {
    const t = refundSlipText({ refund: r, clientName: 'Lakshmi Bakery', shopName: 'Shop', formatDate: () => '13 Dec 2026' });
    expect(t).toContain('Refund paid ₹1,500 · Cash');
    expect(t).toContain('To: Lakshmi Bakery');
    expect(t).toContain('Ref: RFD-1');
  });
});
