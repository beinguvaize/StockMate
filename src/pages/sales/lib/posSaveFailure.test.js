import { describe, it, expect } from 'vitest';
import { posSaveFailure, refusalSentence } from './posSaveFailure';

describe('POS save failure card', () => {
  it('connection dropped: May have saved, never Not saved', () => {
    const c = posSaveFailure({ error: new TypeError('Failed to fetch'), unconfirmed: true });
    expect(c.headline).toBe('May have saved');
    expect(c.mayHaveSaved).toBe(true);
    expect(c.code).toMatch(/^NET-0[23]$/);
    expect(c.sentence).toMatch(/Check Sales history/);
    expect(c.headline).not.toMatch(/Not saved/);
  });

  it('could not store on this computer while offline: Not sent, with the local reason', () => {
    const err = Object.assign(new Error("This computer's storage is full."), { code: 'LOCAL_WRITE_FAILED' });
    const c = posSaveFailure({ error: err, notSaved: true });
    expect(c).toMatchObject({ code: 'NET-01', headline: 'Not sent', mayHaveSaved: false });
    expect(c.sentence).toMatch(/storage is full/);
  });

  it('server refused: Not saved, with the server\'s own sentence after the marker', () => {
    const err = { code: '23514', message: 'CREDIT_LIMIT_EXCEEDED: Client A already owes 900, and this bill adds 200 against an approved limit of 1000' };
    const c = posSaveFailure({ error: err });
    expect(c).toMatchObject({ code: 'DB-04', headline: 'Not saved · Credit limit reached', refusal: 'Credit limit reached', mayHaveSaved: false });
    expect(c.sentence).toBe('Client A already owes 900, and this bill adds 200 against an approved limit of 1000');
  });

  it('a stock refusal names the rule', () => {
    const c = posSaveFailure({ error: { message: 'NEGATIVE_STOCK_BLOCKED: Salt has 2 in stock' } });
    expect(c.headline).toMatch(/Not enough stock$/);
    expect(c.sentence).toBe('Salt has 2 in stock');
  });

  it('a plan limit names the rule and shows the sentence without its tag', () => {
    const c = posSaveFailure({ error: { code: '23514', message: 'PLAN_BILL_LIMIT: This shop has made 300 of its 300 bills for December 2026 on the Growth plan.' } });
    expect(c).toMatchObject({ code: 'PLAN-01', refusal: 'Monthly bill limit reached', mayHaveSaved: false });
    expect(c.sentence).toBe('This shop has made 300 of its 300 bills for December 2026 on the Growth plan.');
    expect(c.sentence).not.toMatch(/PLAN_/);
  });

  it('a throw while saving: May have saved', () => {
    expect(posSaveFailure(null, { thrown: new Error('boom') }).headline).toBe('May have saved');
  });

  it('no error, no card', () => {
    expect(posSaveFailure({ success: true })).toBeNull();
    expect(refusalSentence('NEGATIVE_STOCK_BLOCKED: Rice has 0 in stock')).toBe('Rice has 0 in stock');
  });
});
