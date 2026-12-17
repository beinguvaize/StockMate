import { describe, it, expect, vi, afterEach } from 'vitest';
import { PLANS } from './tenancy';
import {
  lockFromUsage, normalisePlan, planOffer, endedOnText, endedLine,
  isPlanEndedError, announcePlanEnded, gateAction, PLAN_ENDED_EVENT, renewedText, posterBenefits, planRowText,
} from './planLock';

/**
 * The plan-ended lock's pure helpers (server: 20270210). The lock is the
 * server's answer only; the poster's figures come from tenancy.js PLANS.
 */

describe('lockFromUsage: the server decides', () => {
  it('no answer (switch off, read failed, loading) = open', () => {
    expect(lockFromUsage(null).locked).toBe(false);
    expect(lockFromUsage(undefined).locked).toBe(false);
    expect(lockFromUsage({}).locked).toBe(false);
  });
  it('only a real true locks; truthy strings do not', () => {
    expect(lockFromUsage({ locked: true }).locked).toBe(true);
    expect(lockFromUsage({ locked: 'true' }).locked).toBe(false);
    expect(lockFromUsage({ locked: 1 }).locked).toBe(false);
  });
  it('dates are not worked out here: an ENDED state with locked=false stays open', () => {
    const l = lockFromUsage({ locked: false, plan_state: 'ENDED', plan_ended_on: '2026-12-14' });
    expect(l.locked).toBe(false);
    expect(l.planState).toBe('ENDED');
  });
  it('carries the fields the poster needs', () => {
    expect(lockFromUsage({
      locked: true, plan_state: 'ENDED', plan_kind: 'PAID', plan_ends_at: '2026-12-11T00:00:00Z',
      plan_ended_on: '2026-12-14', last_plan: 'pro',
    })).toEqual({
      locked: true, planState: 'ENDED', planKind: 'PAID', endsAt: '2026-12-11T00:00:00Z',
      endedOn: '2026-12-14', lastPlan: 'PRO',
    });
  });
});

describe('normalisePlan: what Renew offers', () => {
  it('paid plans as they are; Free, Starter and unknown are offered Growth', () => {
    expect(normalisePlan('PRO')).toBe('PRO');
    expect(normalisePlan(' enterprise ')).toBe('ENTERPRISE');
    expect(normalisePlan('GROWTH')).toBe('GROWTH');
    expect(normalisePlan('FREE')).toBe('GROWTH');
    expect(normalisePlan('STARTER')).toBe('GROWTH');
    expect(normalisePlan(null)).toBe('GROWTH');
    expect(normalisePlan('GOLD')).toBe('GROWTH');
  });
});

describe('planOffer: the price shown is the price paid', () => {
  it('Pro as the mockup draws it', () => {
    expect(planOffer('PRO')).toEqual({
      plan: 'PRO', label: 'Pro', summary: '3 users · unlimited bills', price: '₹2,999', perDay: 'About ₹8 a day',
    });
  });
  it('Growth', () => {
    const o = planOffer('GROWTH');
    expect(o.price).toBe('₹1,999');
    expect(o.summary).toBe('1 user · 300 bills a month');
    expect(o.perDay).toBe('About ₹5 a day');
  });
  it('no GST words anywhere in the offer', () => {
    for (const p of ['GROWTH', 'PRO', 'ENTERPRISE']) {
      expect(JSON.stringify(planOffer(p))).not.toMatch(/GST|tax/i);
    }
  });
});

describe('endedLine: the kicker (India time)', () => {
  it('a date', () => {
    expect(endedOnText('2026-12-14')).toBe('14 Dec');
    expect(endedLine('2026-12-14')).toBe('Your plan ended on 14 Dec');
  });
  it('a UTC instant late on the 13th is the 14th in India', () => {
    expect(endedOnText('2026-12-13T20:00:00Z')).toBe('14 Dec');
  });
  it('no date or a bad one: no made-up day', () => {
    expect(endedLine(null)).toBe('Your plan has ended');
    expect(endedLine('not a date')).toBe('Your plan has ended');
  });
});

describe('isPlanEndedError / announcePlanEnded: a stale refusal opens the poster', () => {
  afterEach(() => { vi.unstubAllGlobals(); });
  it('recognises the server refusal and the support code, nothing else', () => {
    expect(isPlanEndedError({ message: 'PLAN_ENDED: The plan for this shop has ended.' })).toBe(true);
    expect(isPlanEndedError({ message: 'x', details: 'PLAN-03' })).toBe(true);
    expect(isPlanEndedError('new row violates check constraint PLAN_ENDED')).toBe(true);
    expect(isPlanEndedError({ message: 'PLAN_BILL_LIMIT: 300 bills' })).toBe(false);
    expect(isPlanEndedError({ message: 'Failed to fetch' })).toBe(false);
    expect(isPlanEndedError(null)).toBe(false);
  });
  it('dispatches one window event for a PLAN_ENDED refusal only', () => {
    const dispatchEvent = vi.fn();
    vi.stubGlobal('window', { dispatchEvent });
    expect(announcePlanEnded({ message: 'boom' })).toBe(false);
    expect(dispatchEvent).not.toHaveBeenCalled();
    expect(announcePlanEnded({ message: 'PLAN_ENDED: ended' })).toBe(true);
    expect(dispatchEvent).toHaveBeenCalledTimes(1);
    expect(dispatchEvent.mock.calls[0][0].type).toBe(PLAN_ENDED_EVENT);
  });
  it('safe with no window (server render, node)', () => {
    vi.stubGlobal('window', undefined);
    expect(announcePlanEnded({ message: 'PLAN_ENDED: ended' })).toBe(true);
  });
});

describe('gateAction: a locked action opens the poster and does nothing else', () => {
  it('locked: the action never runs, the click goes no further', () => {
    const fn = vi.fn(); const poster = vi.fn();
    const ev = { preventDefault: vi.fn(), stopPropagation: vi.fn() };
    expect(gateAction(true, poster, fn)(ev)).toBeUndefined();
    expect(fn).not.toHaveBeenCalled();
    expect(poster).toHaveBeenCalledTimes(1);
    expect(ev.preventDefault).toHaveBeenCalled();
    expect(ev.stopPropagation).toHaveBeenCalled();
  });
  it('locked with a plain argument (a row, an id): still only the poster', () => {
    const fn = vi.fn(); const poster = vi.fn();
    gateAction(true, poster, fn)({ id: 'sale-1' });
    gateAction(true, poster, fn)('sale-1');
    expect(fn).not.toHaveBeenCalled();
    expect(poster).toHaveBeenCalledTimes(2);
  });
  it('open: the action runs with its arguments and its answer comes back', () => {
    const fn = vi.fn((a, b) => a + b); const poster = vi.fn();
    expect(gateAction(false, poster, fn)(2, 3)).toBe(5);
    expect(poster).not.toHaveBeenCalled();
  });
});

describe('renewedText (frame 05 line)', () => {
  it('names the plan and the paid-until date in India time', () => {
    expect(renewedText({ plan: 'pro', plan_paid_until: '2027-12-16T20:00:00Z' })).toBe('Pro plan active till 17 Dec 2027');
  });
  it('falls back to a plain line when the plan or the date is unknown', () => {
    expect(renewedText({ plan: 'PRO' })).toBe('Your plan is active again');
    expect(renewedText({ plan: null, plan_paid_until: '2027-12-17' })).toBe('Your plan is active again');
    expect(renewedText({ plan: 'PRO', plan_paid_until: 'not a date' })).toBe('Your plan is active again');
    expect(renewedText(null)).toBe('Your plan is active again');
  });
});

describe('posterBenefits: every tile true of the plan on offer', () => {
  const titles = (p) => posterBenefits(p).map((b) => `${b.title} ${b.sub}`).join(' | ');
  it('Growth: the monthly bill cap from PLANS, not "unlimited"', () => {
    const t = posterBenefits('GROWTH')[0].title;
    expect(t).toBe(`${PLANS.GROWTH.maxInvoices} GST bills a month`);
    expect(t).toBe('300 GST bills a month');
    expect(titles('GROWTH')).not.toMatch(/unlimited/i);
  });
  it('Pro and Enterprise: unlimited bills (no cap in PLANS)', () => {
    expect(posterBenefits('PRO')[0].title).toBe('Unlimited GST bills');
    expect(posterBenefits('ENTERPRISE')[0].title).toBe('Unlimited GST bills');
  });
  it('backups are weekly, kept 90 days: never "daily"', () => {
    for (const p of ['GROWTH', 'PRO', 'ENTERPRISE']) {
      expect(titles(p)).toContain('Backed up for you Weekly, kept 90 days');
      expect(titles(p)).not.toMatch(/daily|every day/i);
    }
  });
});

describe('planRowText: only what PLANS says the plan has', () => {
  it('Growth', () => expect(planRowText('GROWTH')).toBe('Purchases, suppliers and basic reports, 1 user, 300 bills a month'));
  it('Pro', () => expect(planRowText('PRO')).toBe('Detailed reports, payroll, multi-location stock, price lists, up to 3 users'));
  it('Enterprise: no API access or white-label', () => {
    expect(planRowText('ENTERPRISE')).toBe('Everything in Pro, unlimited users, audit log, barcode labels');
    expect(planRowText('ENTERPRISE')).not.toMatch(/api|white/i);
  });
  it('Pro names price lists only while the feature flag is there', () => {
    expect(PLANS.PRO.features).toContain('price_lists');
  });
});
