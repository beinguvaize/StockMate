import { describe, it, expect } from 'vitest';
import { createLoanPayKeys } from './loanPayKeys';

const make = () => { let n = 0; return createLoanPayKeys(() => `key-${++n}`); };

describe('one id per loan payment', () => {
  it('a lost answer keeps the id, also when the dialog is closed and opened again', () => {
    const k = make();
    const first = k.take('L1');
    k.settle('L1', { message: 'TypeError: Failed to fetch' });
    expect(k.take('L1')).toBe(first);
    expect(k.take('L2')).not.toBe(first);
  });
  it('a saved payment retires it, so the next month is a new payment', () => {
    const k = make();
    const first = k.take('L1');
    k.settle('L1', null);
    expect(k.take('L1')).not.toBe(first);
  });
  it('a lost payment that shows in the ledger is done: the next one is new', () => {
    const k = make();
    const first = k.take('L1');
    k.settle('L1', { message: 'Failed to fetch' });
    k.open('L1', [{ id: 'ATX-old' }]);
    expect(k.take('L1')).toBe(first);
    k.open('L1', [{ id: `ATX-EMI-${first}` }]);
    expect(k.take('L1')).not.toBe(first);
  });
  it('found while the dialog is open: that payment is reported once as done', () => {
    const k = make();
    const row = { id: `ATX-EMI-${k.take('L1')}` };
    expect(k.recorded('L1', [])).toBe(null);
    expect(k.recorded('L1', [row])).toBe(row);
    expect(k.recorded('L1', [row])).toBe(null);
  });
  it('only a try without an answer may be saved', () => {
    const k = make();
    k.take('L1');
    k.settle('L1', { message: 'Enter an amount above zero.', code: '22023' });
    expect(k.mayBeSaved('L1')).toBe(false);
    k.settle('L1', { message: 'Failed to fetch' });
    expect(k.mayBeSaved('L1')).toBe(true);
    k.settle('L1', null);
    expect(k.mayBeSaved('L1')).toBe(false);
  });
  it('an undone payment does not block the loan', () => {
    const k = make();
    const first = k.take('L1');
    k.settle('L1', { message: 'This payment was undone.', hint: 'EMI_UNDONE' });
    expect(k.take('L1')).not.toBe(first);
  });
});
