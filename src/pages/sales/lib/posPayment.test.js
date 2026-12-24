import { describe, it, expect } from 'vitest';
import { resolvePaid, owedAfterBill, toAccount, amountChips } from './posPayment';

describe('resolvePaid (the rule the save uses)', () => {
  it('blank: paid in full, or nothing on credit', () => {
    expect(resolvePaid('', 1389, false)).toEqual({ explicitPaid: null, paid: 1389, status: 'COMPLETED', tendered: 1389 });
    expect(resolvePaid('', 1389, true)).toEqual({ explicitPaid: null, paid: 0, status: 'PENDING', tendered: 0 });
  });
  it('typed: capped at the bill; status follows', () => {
    expect(resolvePaid('500', 1389, true)).toMatchObject({ paid: 500, status: 'PARTIAL', tendered: 500 });
    expect(resolvePaid('2000', 1389, false)).toMatchObject({ paid: 1389, status: 'COMPLETED', tendered: 2000 });
    expect(resolvePaid('0', 1389, true)).toMatchObject({ paid: 0, status: 'PENDING' });
  });
});

describe('owed after this bill', () => {
  it('counts only what goes on the account (the drawing: 2,350 + 1,389 - 500 = 3,239)', () => {
    const { paid } = resolvePaid('500', 1389, true);
    expect(owedAfterBill(2350, 1389, paid)).toBe(3239);
    expect(toAccount(1389, paid)).toBe(889);
  });
  it('paid in full adds nothing; nothing paid adds the whole bill', () => {
    expect(owedAfterBill(2350, 1389, 1389)).toBe(2350);
    expect(owedAfterBill(2350, 1389, 0)).toBe(3739);
  });
});

describe('amount chips', () => {
  const vals = (c) => c.map((x) => x.label || x.value);
  it('part payment: two round amounts under the bill, Exact, Nothing now', () => {
    expect(vals(amountChips(1389, { credit: true, hasClient: true }))).toEqual([500, 1000, 'Exact', 'Nothing now']);
  });
  it('paid now: the next notes up, Exact; no Nothing now for a walk-in', () => {
    expect(vals(amountChips(1389, { credit: false, hasClient: false }))).toEqual([1400, 1500, 'Exact']);
    expect(amountChips(1389, {}).find((c) => c.key === 'exact').value).toBe(1389);
  });
});

describe('owedAfterBill: same figures as the phone checkout (owed_with_this_bill_test.dart)', () => {
  it('already owed + this bill - paid now, never below the old dues', () => {
    expect(owedAfterBill(500, 1000, 300)).toBe(1200);
    expect(owedAfterBill(500, 1000, 0)).toBe(1500);
    expect(owedAfterBill(500, 1000, 1000)).toBe(500);
    expect(owedAfterBill(500, 1000, 1200)).toBe(500);
    expect(owedAfterBill(250.5, 389.25, 100)).toBe(539.75);
  });
});
