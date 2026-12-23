import { describe, it, expect, beforeEach, afterEach, vi } from 'vitest';
import { readSavedFigure, saveFigure, dropSavedFigures } from './dashboardSaved.js';
import { dropShell } from './shellCache.js';

describe('saved Dashboard figures', () => {
  beforeEach(() => {
    const m = new Map();
    vi.stubGlobal('localStorage', { getItem: (k) => m.get(k) ?? null, setItem: (k, v) => m.set(k, String(v)), removeItem: (k) => m.delete(k) });
  });
  afterEach(() => vi.unstubAllGlobals());

  it('comes back for the same user, shop and day only', () => {
    saveFigure('u1', 'A', 'kpis', '2026-12-23', { today_sales: 5 }, 111);
    saveFigure('u1', 'A', 'owed', 'now', { total: 9 }, 222);
    expect(readSavedFigure('u1', 'A', 'kpis', '2026-12-23')).toEqual({ value: { today_sales: 5 }, at: 111 });
    expect(readSavedFigure('u1', 'A', 'owed', 'now').value.total).toBe(9);
    expect(readSavedFigure('u1', 'A', 'kpis', '2026-12-24')).toBe(null);
    expect(readSavedFigure('u2', 'A', 'kpis', '2026-12-23')).toBe(null);
    expect(readSavedFigure('u1', 'B', 'kpis', '2026-12-23')).toBe(null);
  });

  it("another shop's figures replace the record; they are never mixed", () => {
    saveFigure('u1', 'A', 'owed', 'now', { total: 9 }, 222);
    saveFigure('u1', 'B', 'kpis', 'd', { today_sales: 1 }, 333);
    expect(readSavedFigure('u1', 'B', 'owed', 'now')).toBe(null);
  });

  it('keeps the time the server gave it: none is made up, and older never replaces newer', () => {
    saveFigure('u1', 'A', 'kpis', 'd', { today_sales: 1 });
    expect(readSavedFigure('u1', 'A', 'kpis', 'd')).toBe(null);
    saveFigure('u1', 'A', 'kpis', 'd', { today_sales: 2 }, 500);
    saveFigure('u1', 'A', 'kpis', 'd', { today_sales: 1 }, 400);
    expect(readSavedFigure('u1', 'A', 'kpis', 'd')).toEqual({ value: { today_sales: 2 }, at: 500 });
  });

  it('a copy timed later than now is not shown and never beats a newer answer', () => {
    const now = Date.now(); const h = 3600_000;
    vi.useFakeTimers({ toFake: ['Date'] });
    try {
      // The clock was three hours ahead when it was saved, then corrected.
      vi.setSystemTime(now + 3 * h); saveFigure('u1', 'A', 'owed', 'now', { total: 1 }, now + 3 * h);
      vi.setSystemTime(now);
      expect(readSavedFigure('u1', 'A', 'owed', 'now')).toBe(null);
      saveFigure('u1', 'A', 'owed', 'now', { total: 2 }, now);
      expect(readSavedFigure('u1', 'A', 'owed', 'now')).toEqual({ value: { total: 2 }, at: now });
      // The clock falls an hour behind: the answer that comes now still wins...
      vi.setSystemTime(now - h); saveFigure('u1', 'A', 'owed', 'now', { total: 3 }, now - h);
      expect(readSavedFigure('u1', 'A', 'owed', 'now').value.total).toBe(3);
      // ...and so does the next one after it is put right.
      vi.setSystemTime(now + h); saveFigure('u1', 'A', 'owed', 'now', { total: 4 }, now + h);
      expect(readSavedFigure('u1', 'A', 'owed', 'now').value.total).toBe(4);
      // A figure still in memory from the fast clock is not saved under that time.
      saveFigure('u1', 'A', 'owed', 'now', { total: 5 }, now + 9 * h);
      expect(readSavedFigure('u1', 'A', 'owed', 'now').value.total).toBe(4);
    } finally { vi.useRealTimers(); }
  });

  it('goes with the saved shell on sign-out', () => {
    saveFigure('u1', 'A', 'owed', 'now', { total: 9 }, 222);
    dropSavedFigures('u2');
    expect(readSavedFigure('u1', 'A', 'owed', 'now')).not.toBe(null);
    dropShell();
    expect(readSavedFigure('u1', 'A', 'owed', 'now')).toBe(null);
  });
});
