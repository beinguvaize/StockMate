// Changing plan (migration 20270181): what the web SAYS about the server's
// quote, scheduled changes and paid-period expiry. The prices themselves are
// the database's (_billing_quote) and are tested in
// supabase/tests/plan_change_proration_expiry_test.sql.
import { describe, it, expect } from 'vitest';
import {
  quoteLines, changeAction, scheduledChangeText, shortDate, wholeRupees, paidPeriodRunning, REFUSED_TEXT,
} from './billing';
import { effectivePlan, paidPeriodPlan, PLAN_GRACE_DAYS } from './tenancy';

const DAY = 86400000;
const NOW = Date.UTC(2027, 5, 12, 6, 30); // 12 Jun 2027, 12:00 IST
const at = (ms) => new Date(ms).toISOString();
const label = (p) => ({ FREE: 'Free', GROWTH: 'Growth', PRO: 'Pro', ENTERPRISE: 'Enterprise' })[p] || p;

describe('quoteLines (the breakdown before paying)', () => {
  // Server quote for Growth 1,999 -> Pro 2,999 six months in (183 of 365 days).
  const upgrade = {
    kind: 'upgrade', plan: 'PRO', from_plan: 'GROWTH', list_price_paise: 299900,
    new_part_paise: 150300, credit_paise: 100200, amount_paise: 50100, days_left: 183,
    valid_until: '2027-12-12T06:30:00Z', minimum_applied: false,
  };
  it('upgrade: price, part for days left, credit, pay now, valid until; lines add up', () => {
    const q = quoteLines(upgrade, label);
    expect(q.rows.map((r) => [r.label, r.value])).toEqual([
      ['Pro plan', '₹2,999 a year'],
      ['Pro for the 183 days left', '₹1,503'],
      ['Credit for Growth already paid', '−₹1,002'],
      ['Pay now', '₹501'],
      ['Valid until', '12 Dec 2027'],
    ]);
    expect(q.payPaise).toBe(50100);
    expect(1503 - 1002).toBe(501);
    expect(q.note).toBe('Your paid-until date stays the same.');
  });
  it('one day left says "day", and the Rs 1 minimum is explained', () => {
    const q = quoteLines({ ...upgrade, days_left: 1, new_part_paise: 800, credit_paise: 700, amount_paise: 100, minimum_applied: true }, label);
    expect(q.rows[1].label).toBe('Pro for the 1 day left');
    expect(q.note).toContain('₹1 is the smallest payment');
  });
  it('renew and new: full price, no credit line', () => {
    const renew = quoteLines({ kind: 'renew', plan: 'GROWTH', list_price_paise: 199900, amount_paise: 199900, valid_until: '2028-12-12T06:30:00Z' }, label);
    expect(renew.rows.map((r) => r.label)).toEqual(['Growth plan', 'Pay now', 'Valid until']);
    expect(renew.rows[2].value).toBe('12 Dec 2028');
    expect(renew.note).toMatch(/after your current paid-until/);
    const fresh = quoteLines({ kind: 'new', plan: 'ENTERPRISE', list_price_paise: 799900, amount_paise: 799900, valid_until: '2027-12-12T00:00:00Z' }, label);
    expect(fresh.rows[1]).toEqual({ label: 'Pay now', value: '₹7,999', strong: true });
    expect(fresh.note).toMatch(/One year from the day you pay/);
  });
  it('refused or empty quote -> nothing to pay', () => {
    expect(quoteLines({ refused: 'DOWNGRADE_SCHEDULE', amount_paise: null })).toBeNull();
    expect(quoteLines(null)).toBeNull();
    expect(REFUSED_TEXT.DOWNGRADE_SCHEDULE).toMatch(/when your paid period ends/);
  });
  it('dates are India dates: 31 Dec 20:00 UTC is 1 Jan in IST', () => {
    expect(shortDate('2027-12-31T20:00:00Z')).toBe('1 Jan 2028');
    expect(shortDate('2028-02-29T06:30:00Z')).toBe('29 Feb 2028');
    expect(shortDate(null)).toBeNull();
    expect(wholeRupees(457500)).toBe('₹4,575');
  });
});

describe('changeAction (which button)', () => {
  const growthPaid = { plan: 'GROWTH', status: 'ACTIVE', plan_paid_until: at(NOW + 183 * DAY) };
  it('paid period running: same = renew, higher = upgrade, lower = switch at end', () => {
    expect(changeAction('GROWTH', growthPaid, NOW)).toBe('renew');
    expect(changeAction('PRO', growthPaid, NOW)).toBe('upgrade');
    const pro = { ...growthPaid, plan: 'PRO' };
    expect(changeAction('GROWTH', pro, NOW)).toBe('schedule');
    expect(changeAction('GROWTH', { ...pro, plan_after_period: 'GROWTH' }, NOW)).toBe('scheduled');
    expect(changeAction('STARTER', { ...growthPaid, plan: 'STARTER' }, NOW)).toBe('renew');
  });
  it('expired, trial, free: buy (new year)', () => {
    expect(changeAction('PRO', { ...growthPaid, plan_paid_until: at(NOW - DAY) }, NOW)).toBe('buy');
    expect(changeAction('GROWTH', { plan: 'FREE', status: 'TRIAL', trial_end_date: at(NOW + 9 * DAY) }, NOW)).toBe('buy');
    expect(changeAction('GROWTH', { plan: 'FREE', status: 'ACTIVE' }, NOW)).toBe('buy');
  });
  it('a plan set up by hand (no paid-until): lower = contact us, same/higher = buy', () => {
    const managed = { plan: 'ENTERPRISE', status: 'ACTIVE', plan_paid_until: null };
    expect(changeAction('PRO', managed, NOW)).toBe('contact');
    expect(changeAction('ENTERPRISE', managed, NOW)).toBe('buy');
    expect(paidPeriodRunning(managed, NOW)).toBe(false);
  });
});

describe('scheduledChangeText', () => {
  it('says when and to what, in the owner\'s words', () => {
    const t = { plan: 'PRO', plan_paid_until: '2027-12-12T06:30:00Z', plan_after_period: 'GROWTH' };
    expect(scheduledChangeText(t, label))
      .toBe('Your Pro plan continues until 12 Dec 2027, then changes to Growth. Pay for Growth then to keep it.');
    expect(scheduledChangeText({ ...t, plan_after_period: 'FREE' }, label))
      .toBe('Your Pro plan continues until 12 Dec 2027, then moves to Free.');
    expect(scheduledChangeText({ ...t, plan_after_period: null }, label)).toBeNull();
  });
});

describe('paid period end (mirrors get_my_effective_plan)', () => {
  const until = Date.UTC(2027, 11, 12, 6, 30);
  const paid = { plan: 'PRO', status: 'ACTIVE', plan_paid_until: at(until) };
  it('grace default is 3 days (owner decision)', () => expect(PLAN_GRACE_DAYS).toBe(3));
  it('running: nothing imposed; in grace: keeps plan; after grace: FREE', () => {
    expect(paidPeriodPlan(paid, until - 1)).toBeNull();
    expect(paidPeriodPlan(paid, until + DAY)).toBeNull();
    expect(paidPeriodPlan(paid, until + 3 * DAY - 1)).toBeNull();
    expect(paidPeriodPlan(paid, until + 3 * DAY)).toBe('FREE');
  });
  it('a chosen lower plan applies at paid-until, then FREE after grace unless paid', () => {
    const t = { ...paid, plan_after_period: 'GROWTH' };
    expect(paidPeriodPlan(t, until - 1)).toBeNull();
    expect(paidPeriodPlan(t, until)).toBe('GROWTH');
    expect(paidPeriodPlan(t, until + 3 * DAY)).toBe('FREE');
    expect(paidPeriodPlan({ ...paid, plan_after_period: 'FREE' }, until)).toBe('FREE');
  });
  it('never touches a NULL-dated (hand-set) plan or a trial', () => {
    expect(paidPeriodPlan({ plan: 'ENTERPRISE', status: 'ACTIVE', plan_paid_until: null }, until * 2)).toBeNull();
    expect(paidPeriodPlan({ plan: 'FREE', status: 'TRIAL', plan_paid_until: at(until - 400 * DAY) }, until)).toBeNull();
    expect(effectivePlan({ plan: 'ENTERPRISE', status: 'ACTIVE' })).toBe('ENTERPRISE');
  });
  it('effectivePlan uses it (live clock)', () => {
    const now = Date.now();
    expect(effectivePlan({ plan: 'PRO', status: 'ACTIVE', plan_paid_until: at(now - 4 * DAY) })).toBe('FREE');
    expect(effectivePlan({ plan: 'PRO', status: 'ACTIVE', plan_paid_until: at(now - DAY) })).toBe('PRO');
    expect(effectivePlan({ plan: 'PRO', status: 'ACTIVE', plan_paid_until: at(now - DAY), plan_after_period: 'GROWTH' })).toBe('GROWTH');
    expect(effectivePlan({ plan: 'PRO', status: 'ACTIVE', plan_paid_until: at(now + DAY), plan_after_period: 'GROWTH' })).toBe('PRO');
  });
});
