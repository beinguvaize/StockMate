/**
 * What to tell a shop about a plan it bought online (tenants.plan_paid_until).
 *
 * Pure, so the boundaries are tested rather than found by waiting a year.
 * The ENTITLEMENT is decided by the server (get_my_effective_plan, 20270174)
 * and mirrored in effectivePlan(); this file only decides what to SAY.
 *
 *   null      nothing to say: never paid online, or more than 30 days left
 *   ENDING    within 30 days of the end:   "Your plan ends on <date>."
 *   GRACE     ended, inside the grace days: "Your plan ended on <date>.
 *             Renew within N days to keep <features>."
 *   ENDED     past grace:                  "Your plan ended. You are on Free."
 *
 * Dates are the SHOP's calendar day (Asia/Kolkata unless the shop's profile
 * says otherwise), never the device's: an end at 02:43 UTC on 11 Dec is
 * 11 Dec in India and was shown as 10 Dec on a Mac set to Canada.
 */
import { PAID_GRACE_DAYS, PLANS } from './tenancy';
import { getAppTimezone } from './utils';

export const RENEW_NOTICE_DAYS = 30;
const DAY = 86400000;

/** "11 December 2027" in the shop's time zone. */
export function shopDateText(ts, tz = getAppTimezone() || 'Asia/Kolkata') {
  if (!ts) return null;
  const d = new Date(ts);
  if (Number.isNaN(d.getTime())) return null;
  return d.toLocaleDateString('en-IN', { day: 'numeric', month: 'long', year: 'numeric', timeZone: tz || 'Asia/Kolkata' });
}

export function paidPlanNotice(tenant, { now = Date.now(), tz } = {}) {
  const end = tenant?.plan_paid_until ? new Date(tenant.plan_paid_until).getTime() : NaN;
  if (!Number.isFinite(end)) return null;
  const plan = String(tenant?.plan || '').toUpperCase();
  const label = PLANS[plan]?.label || plan;
  const endText = shopDateText(end, tz);
  const graceEnd = end + PAID_GRACE_DAYS * DAY;

  if (now > graceEnd) {
    return { kind: 'ENDED', plan, label, endText, text: 'Your plan ended. You are on Free.' };
  }
  if (now >= end) {
    const graceLeft = Math.max(1, Math.ceil((graceEnd - now) / DAY));
    return {
      kind: 'GRACE', plan, label, endText, graceLeft,
      text: `Your plan ended on ${endText}. Renew within ${graceLeft} day${graceLeft === 1 ? '' : 's'} to keep ${label} features.`,
    };
  }
  const daysLeft = Math.ceil((end - now) / DAY);
  if (daysLeft <= RENEW_NOTICE_DAYS) {
    return { kind: 'ENDING', plan, label, endText, daysLeft, text: `Your plan ends on ${endText}. Renew to keep it.` };
  }
  return null;
}

/**
 * Before paying for a DIFFERENT plan while paid time is left: the server
 * starts the new year today and does not carry the remaining time over
 * (grant_paid_plan). Same plan: the year runs on from the current end.
 * Returns the sentence to show, or null.
 */
export function switchPlanWarning(tenant, targetPlan, { now = Date.now(), tz } = {}) {
  const end = tenant?.plan_paid_until ? new Date(tenant.plan_paid_until).getTime() : NaN;
  if (!Number.isFinite(end) || end <= now) return null;
  const current = String(tenant?.plan || '').toUpperCase();
  if (!current || current === String(targetPlan || '').toUpperCase()) return null;
  const cur = PLANS[current]?.label || current;
  const next = PLANS[targetPlan]?.label || targetPlan;
  return `Your ${cur} plan is paid until ${shopDateText(end, tz)}. ${next} starts today for one year, and the paid time left on ${cur} is not carried over.`;
}

/**
 * One word for a shop's online-paid plan, for the admin portal's shop rows:
 *   null    never paid online (plan_paid_until NULL): plans set by hand or
 *           trials, which never expire through this path
 *   PAID    paid time left, more than 30 days
 *   ENDING  30 days or fewer left
 *   GRACE   ended, still inside the grace days (plan still on)
 *   ENDED   past grace: the shop is on Free until it renews
 */
export function paidPlanState(tenant, { now = Date.now() } = {}) {
  const end = tenant?.plan_paid_until ? new Date(tenant.plan_paid_until).getTime() : NaN;
  if (!Number.isFinite(end)) return null;
  if (now > end + PAID_GRACE_DAYS * DAY) return 'ENDED';
  if (now >= end) return 'GRACE';
  return Math.ceil((end - now) / DAY) <= RENEW_NOTICE_DAYS ? 'ENDING' : 'PAID';
}
