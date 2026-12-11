import { describe, it, expect } from 'vitest';
import { effectivePlan, isPaidPlanLapsed, PAID_GRACE_DAYS } from './tenancy';
import { paidPlanNotice, shopDateText, switchPlanWarning, paidPlanState } from './paidPlan';

const DAY = 86400000;
const NOW = Date.parse('2027-06-01T06:00:00Z');
const at = (days) => new Date(NOW + days * DAY).toISOString();
const paid = (days, extra = {}) => ({ plan: 'PRO', status: 'ACTIVE', plan_paid_until: at(days), ...extra });

describe('effective plan of a plan paid online (mirrors get_my_effective_plan)', () => {
  const realNow = Date.now;
  const withNow = (fn) => { Date.now = () => NOW; try { return fn(); } finally { Date.now = realNow; } };

  it('grace is 7 days, same as the server', () => expect(PAID_GRACE_DAYS).toBe(7));
  it('before the end: the stored plan', () => withNow(() => expect(effectivePlan(paid(100))).toBe('PRO')));
  it('inside the 30-day window: the stored plan', () => withNow(() => expect(effectivePlan(paid(10))).toBe('PRO')));
  it('in grace: still the stored plan', () => withNow(() => {
    expect(effectivePlan(paid(-3))).toBe('PRO');
    expect(effectivePlan(paid(-6.9))).toBe('PRO');
  }));
  it('after grace: FREE, stored plan untouched', () => withNow(() => {
    const t = paid(-8);
    expect(effectivePlan(t)).toBe('FREE');
    expect(t.plan).toBe('PRO');
    expect(isPaidPlanLapsed(t)).toBe(true);
  }));
  it('NULL paid-until: today\'s behaviour (hand-set plans keep working)', () => withNow(() => {
    expect(effectivePlan({ plan: 'ENTERPRISE', status: 'ACTIVE', plan_paid_until: null })).toBe('ENTERPRISE');
    expect(isPaidPlanLapsed({ plan: 'PRO' })).toBe(false);
  }));
  it('trial shop with NULL paid-until: trial rules unchanged', () => withNow(() => {
    expect(effectivePlan({ plan: 'GROWTH', status: 'TRIAL', trial_end_date: at(20) })).toBe('PRO');
    expect(effectivePlan({ plan: 'GROWTH', status: 'TRIAL', trial_end_date: at(-200) })).toBe('FREE');
  }));
});

describe('paidPlanNotice', () => {
  const n = (days, extra) => paidPlanNotice(paid(days, extra), { now: NOW, tz: 'Asia/Kolkata' });
  it('nothing to say: never paid online, or more than 30 days left', () => {
    expect(paidPlanNotice({ plan: 'PRO' }, { now: NOW })).toBeNull();
    expect(n(31)).toBeNull();
  });
  it('ENDING inside 30 days', () => {
    const x = n(10);
    expect(x.kind).toBe('ENDING');
    expect(x.text).toBe('Your plan ends on 11 June 2027. Renew to keep it.');
    expect(n(30).kind).toBe('ENDING');
  });
  it('GRACE after the end', () => {
    const x = n(-3);
    expect(x.kind).toBe('GRACE');
    expect(x.text).toBe('Your plan ended on 29 May 2027. Renew within 4 days to keep Pro features.');
    expect(n(-6.9).text).toMatch(/within 1 day to keep/);
  });
  it('ENDED after grace', () => {
    expect(n(-8)).toMatchObject({ kind: 'ENDED', text: 'Your plan ended. You are on Free.' });
  });
});

describe('dates are the shop\'s day, not the device\'s', () => {
  const end = '2026-12-11T02:43:16Z'; // the demo shop's paid-until
  it('India shows 11 December; a Canadian clock would have said 10', () => {
    expect(shopDateText(end, 'Asia/Kolkata')).toBe('11 December 2026');
    expect(shopDateText(end, 'America/Toronto')).toBe('10 December 2026');
  });
  it('bad input', () => {
    expect(shopDateText(null)).toBeNull();
    expect(shopDateText('nope')).toBeNull();
  });
});

describe('switchPlanWarning (server rule: a different plan starts today)', () => {
  const opt = { now: NOW, tz: 'Asia/Kolkata' };
  it('different plan with paid time left: says the time is not carried over', () => {
    expect(switchPlanWarning(paid(100), 'ENTERPRISE', opt))
      .toBe('Your Pro plan is paid until 9 September 2027. Enterprise starts today for one year, and the paid time left on Pro is not carried over.');
  });
  it('same plan, no paid time, or never paid: nothing', () => {
    expect(switchPlanWarning(paid(100), 'PRO', opt)).toBeNull();
    expect(switchPlanWarning(paid(-3), 'ENTERPRISE', opt)).toBeNull();
    expect(switchPlanWarning({ plan: 'PRO' }, 'ENTERPRISE', opt)).toBeNull();
  });
});

describe('paidPlanState (admin portal shop rows)', () => {
  it.each([
    [null, null], [100, 'PAID'], [31, 'PAID'], [30, 'ENDING'], [1, 'ENDING'],
    [-1, 'GRACE'], [-6.9, 'GRACE'], [-7.1, 'ENDED'], [-400, 'ENDED'],
  ])('%s days -> %s', (days, want) => {
    const t = days === null ? { plan: 'ENTERPRISE', plan_paid_until: null } : paid(days);
    expect(paidPlanState(t, { now: NOW })).toBe(want);
  });
});
