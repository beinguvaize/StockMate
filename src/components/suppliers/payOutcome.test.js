import { describe, it, expect } from 'vitest';
import { payOutcome } from './payOutcome';

describe('payOutcome', () => {
  it('a dropped connection may have saved: never "Not saved", offers a safe retry', () => {
    const o = payOutcome(new TypeError('Failed to fetch'));
    expect(o.unconfirmed).toBe(true);
    expect(o.canRetry).toBe(true);
    expect(o.text).toMatch(/may have been saved/i);
    expect(o.text).toMatch(/will not be paid twice/);
    expect(o.text).not.toMatch(/not saved/i);
  });

  it('a line payment has no server guard, so it is told to check first, not retry', () => {
    const o = payOutcome(new Error('The request timed out'), { line: true });
    expect(o.unconfirmed).toBe(true);
    expect(o.canRetry).toBe(false);
    expect(o.text).toMatch(/check the ledger before paying again/i);
  });

  it('a server rejection shows the server\'s own reason', () => {
    const o = payOutcome(new Error('Access denied'));
    expect(o.unconfirmed).toBe(false);
    expect(o.tone).toBe('bad');
    expect(o.text).toContain('Access denied');
  });
});
