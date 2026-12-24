import { describe, it, expect } from 'vitest';
import { posSaveFailure, refusalSentence } from './posSaveFailure';
import { editFailureMessage } from './saleSaveOutcome';
import { classifyError } from '../../../lib/errorCodes';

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

// edit_sale (20270227) refuses an edit that would take paid below money
// collected later on the bill. PostgREST hands back code P0001 + the hint.
describe('edit refused: money already collected', () => {
  const err = {
    code: 'P0001',
    hint: 'PAID_BELOW_COLLECTED',
    message: 'PAID_BELOW_COLLECTED: This bill has \u20b9120.00 collected later; paid cannot go below that.',
  };

  it('the edit form card: Not saved, the rule, the server sentence without the marker', () => {
    const c = posSaveFailure({ error: err });
    expect(c).toMatchObject({
      code: 'DB-06', headline: 'Not saved · Money already collected',
      refusal: 'Money already collected', mayHaveSaved: false,
    });
    expect(c.sentence).toBe('This bill has \u20b9120.00 collected later; paid cannot go below that.');
  });

  it('the edit notification: the sentence, never the marker or a bare failure', () => {
    const m = editFailureMessage({ error: err });
    expect(m).toBe('Update failed: This bill has \u20b9120.00 collected later; paid cannot go below that.');
    expect(m).not.toMatch(/PAID_BELOW_COLLECTED/);
  });

  it('a queued desktop edit refused on replay: SYNC-03 with DB-06 beside the server sentence', () => {
    // syncEngine stores lastError = err.message and lastCode = classifyError(err).code.
    expect(classifyError(err).code).toBe('DB-06');
    expect(refusalSentence(err.message)).toBe('This bill has \u20b9120.00 collected later; paid cannot go below that.');
  });

  it('the total cut below the collections: refund-first sentence, same card title', () => {
    const cut = {
      code: 'P0001', hint: 'PAID_BELOW_COLLECTED',
      message: 'PAID_BELOW_COLLECTED: \u20b9120.00 was collected on this bill later, more than the new total \u20b9100.00. Reverse \u20b920.00 of that collection first (Reverse collection on this bill), then edit.',
    };
    const c = posSaveFailure({ error: cut });
    expect(c).toMatchObject({ code: 'DB-06', headline: 'Not saved · Money already collected', refusal: 'Money already collected' });
    expect(c.sentence).toBe('\u20b9120.00 was collected on this bill later, more than the new total \u20b9100.00. Reverse \u20b920.00 of that collection first (Reverse collection on this bill), then edit.');
    expect(editFailureMessage({ error: cut })).toBe('Update failed: ' + c.sentence);
  });

  it('other edit failures keep their wording', () => {
    expect(editFailureMessage({ error: { message: 'Access denied' } })).toBe('Update failed: Access denied');
  });
});

describe('an edit refusal is said once: by the card, not a toast as well', () => {
  it('a refusal the card handles gets no toast', async () => {
    const { editToastMessage } = await import('./saleSaveOutcome');
    const refused = { error: { message: 'PAID_BELOW_COLLECTED: This bill has ₹600.00 collected later.' } };
    expect(posSaveFailure(refused).refusal).toBe('Money already collected');
    expect(editToastMessage(refused, posSaveFailure)).toBe(null);
  });
  it('no card, the toast as before; no error, nothing', async () => {
    const { editToastMessage, editFailureMessage } = await import('./saleSaveOutcome');
    const refused = { error: { message: 'Something else' } };
    expect(editToastMessage(refused, () => null)).toBe(editFailureMessage(refused));
    expect(editToastMessage({ success: true }, posSaveFailure)).toBe(null);
  });
});
