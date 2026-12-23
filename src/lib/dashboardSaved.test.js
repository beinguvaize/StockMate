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
    saveFigure('u1', 'A', 'owed', 'now', { total: 9 });
    saveFigure('u1', 'B', 'kpis', 'd', { today_sales: 1 });
    expect(readSavedFigure('u1', 'B', 'owed', 'now')).toBe(null);
  });

  it('goes with the saved shell on sign-out', () => {
    saveFigure('u1', 'A', 'owed', 'now', { total: 9 });
    dropSavedFigures('u2');
    expect(readSavedFigure('u1', 'A', 'owed', 'now')).not.toBe(null);
    dropShell();
    expect(readSavedFigure('u1', 'A', 'owed', 'now')).toBe(null);
  });
});
