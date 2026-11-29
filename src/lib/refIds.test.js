import { describe, it, expect, vi, afterEach } from 'vitest';
import { generateRef, refTail, randomChars } from './utils';
import { newSupplierPaymentId } from './bills';

/**
 * Reference ids that are primary keys on the server.
 *
 * generateRef('SAL') used to be SAL-<4 time chars><2 random>: 1,296 values per
 * 28-minute clock cycle. process_sale reads an id it already holds as a replay
 * and returns early, so a second, DIFFERENT sale with a colliding id was
 * dropped without an error.
 */

afterEach(() => { vi.restoreAllMocks(); });

describe('generateRef', () => {
  it('1,000,000 ids in ONE millisecond (clock stubbed): zero collisions', () => {
    vi.spyOn(Date, 'now').mockReturnValue(1764400000000);
    vi.spyOn(Math, 'random').mockReturnValue(0.5); // proves Math.random is not the source
    const seen = new Set();
    for (let i = 0; i < 1_000_000; i += 1) seen.add(generateRef('SAL'));
    expect(seen.size).toBe(1_000_000);
  }, 60_000);

  it('keeps the readable prefix and a 6-character tail in the old shape', () => {
    vi.spyOn(Date, 'now').mockReturnValue(1764400000000);
    const id = generateRef('SAL');
    expect(id).toMatch(/^SAL-[0-9A-Z]{12}-[0-9A-Z]{6}$/);
    // Tail = 4 time characters (unchanged rule) + 2 random.
    expect(refTail(id).slice(0, 4)).toBe((1764400000000).toString(36).slice(-4).toUpperCase());
    expect(generateRef()).toMatch(/^REF-/);
  });

  it('randomChars is uniform-ish over its alphabet and honours a custom one', () => {
    const s = randomChars(36_000);
    const counts = {};
    for (const ch of s) counts[ch] = (counts[ch] || 0) + 1;
    expect(Object.keys(counts)).toHaveLength(36);
    for (const n of Object.values(counts)) { expect(n).toBeGreaterThan(800); expect(n).toBeLessThan(1200); }
    expect(randomChars(50, 'AB')).toMatch(/^[AB]{50}$/);
  });
});

describe('old ids still work', () => {
  it('the printed bill number is the last part, for old and new ids alike', () => {
    expect(refTail('SAL-K7F2MX')).toBe('K7F2MX');
    expect(refTail('sal-k7f2mx')).toBe('K7F2MX');
    expect(refTail('SAL-3KD9QX7MTB2H-K7F2MX')).toBe('K7F2MX');
    expect(refTail('INV-SAL-K7F2MX')).toBe('K7F2MX');
    expect(refTail('')).toBe('');
    expect(refTail(null)).toBe('');
  });

  it('every display that splits on "-" gets the same 6 characters from a new id', () => {
    const id = generateRef('SAL');
    expect(id.split('-').pop()).toHaveLength(6);
    expect(`INV-${id}`.split('-').pop()).toBe(id.split('-').pop());
  });

  it('supplier payment ids keep their shape with the crypto default', () => {
    const id = newSupplierPaymentId();
    expect(id).toMatch(/^SUPP-[0-9A-Z]+[A-Z][0-9A-Z]{3}$/);
    expect(id).not.toMatch(/-\d+$/);
    const ids = new Set(Array.from({ length: 2000 }, () => newSupplierPaymentId(1700000000000)));
    expect(ids.size).toBeGreaterThan(1990);
  });
});
