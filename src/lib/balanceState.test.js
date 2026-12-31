import { describe, it, expect } from 'vitest';
import { balanceState } from './balanceState';

describe('balanceState', () => {
  it('positive balance owes, shown positive', () => {
    expect(balanceState(18450)).toEqual({ state: 'owes', abs: 18450, word: 'Owes you' });
  });
  it('negative balance is an advance with no minus sign', () => {
    expect(balanceState(-2000)).toEqual({ state: 'advance', abs: 2000, word: 'Advance' });
  });
  it('zero and within half a rupee is settled', () => {
    for (const v of [0, 0.5, -0.5, 0.49, -0.2, '0', null, undefined, NaN]) {
      expect(balanceState(v)).toEqual({ state: 'settled', abs: 0, word: 'Settled' });
    }
  });
  it('just past half a rupee is not settled', () => {
    expect(balanceState(0.51).state).toBe('owes');
    expect(balanceState(-0.51).state).toBe('advance');
  });
  it('reads numeric strings from the database', () => {
    expect(balanceState('1180.50')).toMatchObject({ state: 'owes', abs: 1180.5 });
  });
});
