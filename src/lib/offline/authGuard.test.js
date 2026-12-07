import { describe, it, expect } from 'vitest';
import { graceDaysFor, graceInfo, isGraceValid } from './authGuard.js';

const DAY = 86400000;
const T0 = Date.UTC(2026, 0, 1);
const bs = (plan, status = 'ACTIVE') => ({ validatedAt: T0, subscription: { plan, status } });

describe('graceDaysFor', () => {
  it('gives paid plans 30 days', () => {
    for (const p of ['GROWTH', 'PRO', 'ENTERPRISE']) expect(graceDaysFor(p, 'ACTIVE')).toBe(30);
  });
  it('gives FREE 7 days, but a trial 30', () => {
    expect(graceDaysFor('FREE', 'ACTIVE')).toBe(7);
    expect(graceDaysFor('FREE', 'TRIAL')).toBe(30);
    expect(graceDaysFor('free', 'trial')).toBe(30);
  });
  it('unknown or missing plan follows the STARTER alias', () => {
    expect(graceDaysFor(null, null)).toBe(graceDaysFor('STARTER', null));
  });
});

describe('graceInfo', () => {
  it('Growth: 30 days, ceil days left', () => {
    const g = graceInfo(bs('GROWTH'), T0 + 10 * DAY + 1);
    expect(g.graceDays).toBe(30);
    expect(g.expiresAt).toBe(T0 + 30 * DAY);
    expect(g.daysLeft).toBe(20);
    expect(g.expired).toBe(false);
    expect(g.clockBack).toBe(false);
  });
  it('Free: 7 days', () => {
    const g = graceInfo(bs('FREE'), T0 + 3 * DAY);
    expect(g.graceDays).toBe(7);
    expect(g.daysLeft).toBe(4);
  });
  it('boundary: valid just before, expired exactly at expiry, daysLeft never negative', () => {
    expect(graceInfo(bs('GROWTH'), T0 + 30 * DAY - 1).expired).toBe(false);
    expect(graceInfo(bs('GROWTH'), T0 + 30 * DAY).expired).toBe(true);
    expect(graceInfo(bs('GROWTH'), T0 + 40 * DAY).daysLeft).toBe(0);
    expect(graceInfo(bs('FREE'), T0 + 8 * DAY).expired).toBe(true);
  });
  it('clockBack when now is >6h behind the max seen time', () => {
    const now = T0 + 5 * DAY;
    expect(graceInfo(bs('GROWTH'), now, now + 7 * 3600000).clockBack).toBe(true);
    expect(graceInfo(bs('GROWTH'), now, now + 5 * 3600000).clockBack).toBe(false);
  });
  it('clockBack when now is >6h before validatedAt', () => {
    expect(graceInfo(bs('GROWTH'), T0 - 7 * 3600000).clockBack).toBe(true);
    expect(graceInfo(bs('GROWTH'), T0 - 5 * 3600000).clockBack).toBe(false);
  });
});

describe('isGraceValid', () => {
  it('uses the plan grace', () => {
    expect(isGraceValid(bs('GROWTH'), T0 + 20 * DAY)).toBe(true);
    expect(isGraceValid(bs('FREE'), T0 + 20 * DAY)).toBe(false);
  });
  it('is false when the clock went back or no snapshot', () => {
    expect(isGraceValid(bs('GROWTH'), T0 + DAY, T0 + 3 * DAY)).toBe(false);
    expect(isGraceValid({}, T0)).toBe(false);
  });
});

// ── Offline subscription gaps (clock, trial, login count) ────────────────
import { offlineDaysLeft, clockMovedBack, CLOCK_SLACK_MS } from './authGuard.js';

const H = 3600000;

describe('clock moved back', () => {
  it('gives no extra days: the allowance runs on the latest time seen', () => {
    const seen = T0 + 20 * DAY;
    const honest = graceInfo(bs('GROWTH'), seen, seen);
    const rolled = graceInfo(bs('GROWTH'), T0 + 2 * DAY, seen); // clock set back 18 days
    expect(rolled.daysLeft).toBe(honest.daysLeft);
    expect(rolled.daysLeft).toBe(10);
    expect(rolled.effectiveNow).toBe(seen);
  });
  it('rolled back past expiry stays expired', () => {
    expect(graceInfo(bs('GROWTH'), T0 + DAY, T0 + 31 * DAY).expired).toBe(true);
  });
  it('a bill is refused only beyond the slack', () => {
    expect(CLOCK_SLACK_MS).toBe(6 * H);
    const seen = T0 + 5 * DAY;
    expect(clockMovedBack(seen - 7 * H, seen)).toBe(true);
    expect(clockMovedBack(seen - 5 * H, seen)).toBe(false);
    expect(clockMovedBack(seen + H, seen)).toBe(false);
    expect(clockMovedBack(T0, 0)).toBe(false); // nothing seen yet: never refuse
  });
});

describe('clock frozen', () => {
  it('a clock held still between launches still runs the allowance down', () => {
    // The hourly tick and every write raised maxSeen to day 25; the clock now reads day 5 again.
    const g = graceInfo(bs('GROWTH'), T0 + 5 * DAY, T0 + 25 * DAY);
    expect(g.daysLeft).toBe(5);
    expect(g.clockBack).toBe(true); // and the lock screen asks to fix the date
  });
});

describe('time-zone change', () => {
  it('moves nothing: Date.now() is UTC epoch, so a zone change is not a clock change', () => {
    // A trip from India (UTC+5:30) to Dubai (UTC+4) changes wall time, not epoch.
    const now = T0 + 3 * DAY;
    const sameInstant = new Date(now).getTime();
    expect(clockMovedBack(sameInstant, now)).toBe(false);
    expect(graceInfo(bs('GROWTH'), sameInstant, now).clockBack).toBe(false);
  });
  it('even a whole-day zone hop (+14h to -12h wall time) is the same instant', () => {
    const now = T0 + 3 * DAY;
    expect(clockMovedBack(now, now)).toBe(false);
  });
  it('a small correction (a few minutes back) is inside the slack', () => {
    const seen = T0 + 3 * DAY;
    expect(clockMovedBack(seen - 10 * 60000, seen)).toBe(false);
    expect(graceInfo(bs('GROWTH'), seen - 10 * 60000, seen).clockBack).toBe(false);
  });
});

describe('trial ending inside the window', () => {
  const V = Date.UTC(2026, 9, 1); // validated online 1 Oct 2026 (after enforcement start)
  const trial = (trialEndDate) => ({ validatedAt: V, subscription: { plan: 'FREE', status: 'TRIAL', trialEndDate } });

  it('caps the window where the trial lapses online (end + 7 days)', () => {
    const g = graceInfo(trial('2026-10-11T00:00:00Z'), V);
    expect(g.trialCapped).toBe(true);
    expect(g.expiresAt).toBe(Date.UTC(2026, 9, 18)); // 11 Oct + 7
    expect(g.graceDays).toBe(17);
  });
  it('never less than FREE 7 days from the online check', () => {
    const g = graceInfo(trial('2026-09-20T00:00:00Z'), V); // lapsed 27 Sep, before validation
    expect(g.expiresAt).toBe(V + 7 * DAY);
    expect(g.graceDays).toBe(7);
  });
  it('a trial ending after the window keeps 30 days', () => {
    const g = graceInfo(trial('2026-12-31T00:00:00Z'), V);
    expect(g.trialCapped).toBe(false);
    expect(g.graceDays).toBe(30);
  });
  it('a snapshot without a trial end date keeps 30 days (as before)', () => {
    expect(graceInfo(trial(null), V).graceDays).toBe(30);
  });
  it('expires at the cap, not at 30 days', () => {
    expect(graceInfo(trial('2026-10-11T00:00:00Z'), Date.UTC(2026, 9, 18)).expired).toBe(true);
    expect(graceInfo(trial('2026-10-11T00:00:00Z'), Date.UTC(2026, 9, 18) - 1).expired).toBe(false);
  });
});

describe('offlineDaysLeft (sign-in screen count)', () => {
  it('uses the same count: 30 paid, 30 trial, 7 free', () => {
    expect(offlineDaysLeft(bs('GROWTH'), T0)).toBe(30);
    expect(offlineDaysLeft(bs('FREE', 'TRIAL'), T0)).toBe(30);
    expect(offlineDaysLeft(bs('FREE'), T0)).toBe(7);
    expect(offlineDaysLeft(bs('FREE'), T0 + 3 * DAY)).toBe(4);
  });
  it('follows the trial cap and the latest time seen', () => {
    const V = Date.UTC(2026, 9, 1);
    const b = { validatedAt: V, subscription: { plan: 'FREE', status: 'TRIAL', trialEndDate: '2026-10-11T00:00:00Z' } };
    expect(offlineDaysLeft(b, V)).toBe(17);
    expect(offlineDaysLeft(bs('GROWTH'), T0 + DAY, T0 + 20 * DAY)).toBe(10);
  });
  it('is 0 with no snapshot', () => {
    expect(offlineDaysLeft(null, T0)).toBe(0);
  });
});
