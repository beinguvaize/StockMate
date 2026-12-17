/**
 * Multi-tenancy configuration & plan-based feature flags.
 * Module gating, plan definitions, and tenant utilities.
 */

// --- Plan Definitions ---
// Single source of truth, aligned 1:1 with the public pricing page at
// bookledger.in/pricing (website pricing wins — decided Jul 2026).
// Ladder: FREE < GROWTH < PRO < ENTERPRISE.
// maxInvoices: monthly BILL cap (-1 = unlimited). Counter/POS bills and
//              invoices count together.
// maxUsers:    seat cap (-1 = unlimited)
// The SERVER enforces both (plan_limits() in migration 20270207); these
// numbers are for display and must match it (tenancy.limits.test.js checks).
// Growth 1 user / 300 bills and Pro 3 users: owner's decision, 16 Dec 2026.
export const PLANS = {
  FREE: {
    label: 'Free',
    price: '₹0',
    modules: ['dashboard', 'inventory', 'sales', 'clients', 'expenses', 'daybook', 'invoices'],
    features: [],
    maxUsers: 1,
    maxInvoices: 100,
    color: 'bg-muted text-ink-secondary',
  },
  GROWTH: {
    label: 'Growth',
    price: '₹1,999/yr',
    modules: [
      'dashboard', 'inventory', 'sales', 'clients', 'expenses', 'daybook', 'invoices',
      // Payroll moved to Pro (owner's decision, Dec 2026). A Growth shop that
      // already ran payroll keeps it to the end of its paid period: see
      // mayKeepPayroll below and supabase payroll_grandfathered().
      'purchases', 'suppliers', 'reports', 'estimates',
      // A salon or tuition centre on Growth IS the customer for appointments.
      // It sat in ENTERPRISE only, so the vertical's own feature was unreachable
      // to everyone who would buy it — the comment below records that Enterprise
      // was a conservative default to be moved down.
      'appointments',
    ],
    features: ['gstr_export', 'offline_30_days'],
    maxUsers: 1,
    maxInvoices: 300,
    color: 'bg-emerald-50 text-emerald-600',
  },
  PRO: {
    label: 'Pro',
    price: '₹2,999/yr',
    modules: [
      'dashboard', 'inventory', 'sales', 'clients', 'expenses', 'daybook', 'invoices',
      'purchases', 'suppliers', 'vehicles', 'orders', 'payroll', 'reports',
      'estimates', 'manufacturing', 'accounts',
      // These lists are explicit, not cumulative: adding a module to GROWTH
      // does NOT give it to PRO. Every trial resolves to PRO through
      // effectivePlan(), so omitting it here would leave every trialling
      // services tenant locked out of the thing they signed up for.
      'appointments',
    ],
    // reports_detailed: the PRO half of the reports split (lib/reportsView
    // REPORT_CATALOGUE `plan`); Growth has the basic reports.
    features: ['price_lists', 'wac_costing', 'gstr_export', 'multi_location_inventory', 'offline_30_days', 'reports_detailed'],
    maxUsers: 3,
    maxInvoices: -1,
    color: 'bg-blue-50 text-blue-600',
  },
  ENTERPRISE: {
    label: 'Enterprise',
    price: '₹7,999/yr',
    modules: [
      'dashboard', 'inventory', 'sales', 'clients', 'expenses', 'daybook', 'invoices',
      'purchases', 'suppliers', 'vehicles', 'orders', 'payroll', 'reports',
      'estimates', 'manufacturing', 'accounts',
      // Niche modules with no tier until now, so their routes were open to
      // every plan. Enterprise is the conservative home for them; move them
      // down if any are meant to be sold lower.
      'appointments', 'kds', 'labels',
      'users', 'settings', 'audit-log',
    ],
    features: ['price_lists', 'wac_costing', 'gstr_export', 'multi_location_inventory', 'api_access', 'white_label', 'priority_support', 'offline_30_days', 'reports_detailed'],
    maxUsers: -1,
    maxInvoices: -1,
    color: 'bg-purple-50 text-purple-600',
  },
  // Legacy alias — old tenants row may still say STARTER until the DB
  // migration runs; treat it as GROWTH (grandfathered) so nothing breaks.
  STARTER: null, // resolved below
};
PLANS.STARTER = PLANS.GROWTH;

// Ladder order for "minimum plan" comparisons.
export const PLAN_ORDER = { FREE: 0, STARTER: 1, GROWTH: 1, PRO: 2, ENTERPRISE: 3 };

/**
 * Returns the limits for a given plan.
 */
export const getPlanLimits = (plan) => {
  const p = PLANS[plan] || PLANS.STARTER;
  return { maxUsers: p.maxUsers, maxInvoices: p.maxInvoices };
};

/**
 * Check if a module is accessible under a given plan.
 * Admin-only modules (users, settings) always require ENTERPRISE or admin role.
 */
/**
 * Settings and Users are SELF-SERVICE, not premium.
 *
 * They were ENTERPRISE-only in the module lists, so a Free, Growth or Pro tenant
 * could not open Settings to enter their own GST number, bank details or
 * printing setup -- and could not open Users at all, while the pricing page sold
 * Growth on "3 users" and Pro on "5 users". Seat COUNTS are still enforced,
 * separately, by maxUsers; being able to reach the page is not the paid part.
 *
 * The audit log stays on Enterprise. That one genuinely is a premium feature
 * rather than a tenant managing its own shop.
 */
const SELF_SERVICE_MODULES = ['settings', 'users'];

export const isModuleAvailable = (plan, moduleKey) => {
  if (SELF_SERVICE_MODULES.includes(moduleKey)) return true;
  const planConfig = PLANS[plan] || PLANS.STARTER;
  return planConfig.modules.includes(moduleKey);
};

/**
 * Check if the plan supports a specific feature flag.
 */
export const hasFeature = (plan, featureKey) => {
  const planConfig = PLANS[plan] || PLANS.STARTER;
  return planConfig.features?.includes(featureKey) || false;
};

/**
 * Get the minimum plan required for a module.
 */
export const getRequiredPlan = (moduleKey) => {
  for (const [planName, config] of Object.entries(PLANS)) {
    if (config.modules.includes(moduleKey)) return planName;
  }
  return 'ENTERPRISE';
};

/**
 * Get plan badge styling.
 */
export const getPlanBadge = (plan) => {
  return PLANS[plan]?.color || PLANS.STARTER.color;
};

/**
 * Tenant status definitions.
 */
export const TENANT_STATUS = {
  ACTIVE: { label: 'Active', color: 'bg-green-50 text-green-600' },
  SUSPENDED: { label: 'Suspended', color: 'bg-red-50 text-red-600' },
  TRIAL: { label: 'Trial', color: 'bg-amber-50 text-amber-600' }
};

// ── Trial ────────────────────────────────────────────────────────────────────
//
// A trial GRANTS access; it is not merely a label. Until this existed, a new
// signup was written with status='TRIAL' and plan='FREE', so "Start free trial"
// on the website handed them the Free tier and they never saw a paid feature.
// Meanwhile nothing enforced the end date, so tenants whose signup happened to
// pass ENTERPRISE kept everything, for free, indefinitely.
//
// 60 days, decided 20 Aug 2026 -- the length the edge function already grants
// and the one existing trial_end_date values were written against, so nobody's
// trial is shortened by the decision. The landing copy said 30 and was wrong.
//
// It went to 180 on 29 Sep 2026 and came back on 1 Oct, before the edge
// function was ever redeployed -- so production never granted anything but 60
// and no trial was affected either way. Kept as a note because the site said
// six months for two days, and because it is the standing example of the rule:
// create-tenant writes trial_end_date at signup, so the offer is whatever THAT
// function grants, no matter what this constant says.

/** Days a trial runs. Must match create-tenant and the pricing page. */
export const TRIAL_DAYS = 60;

/** What a trial is worth while it lasts. */
export const TRIAL_PLAN = 'PRO';

/**
 * Days after expiry before access actually drops. Cutting a shop off mid-sale
 * with no warning reads as an outage, not a billing event; the banner counts
 * down through this window.
 */
export const TRIAL_GRACE_DAYS = 7;

/**
 * The day trial enforcement began.
 *
 * Grace is counted from the LATER of the trial's own end and this date, so a
 * tenant whose trial lapsed while nothing enforced it still gets the full
 * warning window from the moment enforcement shipped. Without it, the deploy
 * that turned enforcement on would have cut Aisha Store (39 days past) and
 * Shibily stores (11 days past) from their plans to FREE the instant it landed,
 * with no notice at all -- which is not a billing event to them, it is an
 * outage.
 *
 * It is a fixed date rather than "now" so the window closes on a real day and
 * does not slide forward on every page load.
 */
export const TRIAL_ENFORCEMENT_START = '2026-08-20T00:00:00Z';

const dayDiff = (a, b) => Math.ceil((a - b) / 86400000);

/** Days left before the trial ends. Negative once it has. */
export const trialDaysLeft = (tenant) => {
  if (tenant?.status !== 'TRIAL' || !tenant?.trial_end_date) return null;
  return dayDiff(new Date(tenant.trial_end_date), new Date());
};

/** True once the trial end date has passed, grace or not. */
export const isTrialExpired = (tenant) => {
  const left = trialDaysLeft(tenant);
  return left !== null && left <= 0;
};

/**
 * True once even the grace period is used up and access should drop.
 * Grace runs from the later of the trial end and TRIAL_ENFORCEMENT_START.
 */
export const isTrialLapsed = (tenant) => {
  if (trialDaysLeft(tenant) === null) return false;
  return Date.now() > trialLapseAt(tenant.trial_end_date);
};

/**
 * The moment a trial that ends at `trialEndDate` lapses (access drops to
 * FREE): grace days after the later of the end and TRIAL_ENFORCEMENT_START.
 * Epoch ms, or null without a valid date. The one definition, used online
 * (isTrialLapsed) and by the desktop's offline window (authGuard graceInfo).
 */
export const trialLapseAt = (trialEndDate) => {
  const ends = trialEndDate ? new Date(trialEndDate).getTime() : NaN;
  if (!Number.isFinite(ends)) return null;
  const from = Math.max(ends, new Date(TRIAL_ENFORCEMENT_START).getTime());
  return from + TRIAL_GRACE_DAYS * 86400000;
};

// ── Paid period end (pay once for a year, migration 20270181) ────────────────
//
// A plan bought online runs to plan_paid_until. At that moment the shop moves
// to plan_after_period if the owner chose one (downgrade, or FREE to cancel);
// PLAN_GRACE_DAYS later a shop that did not renew is FREE. The database's
// get_my_effective_plan() applies the same rule to every server gate, and an
// hourly job writes it into tenants.plan so the phone agrees. Never applies to
// a trial, nor to a plan with no paid-until date (set up by hand).

/** Days after the paid-until date before an unrenewed shop drops to FREE.
 *  Owner decision; must match billing_grace_days() in the database. */
export const PLAN_GRACE_DAYS = 3;

const DAY_MS = 86400000;

/**
 * The plan a PAID period's end imposes right now, or null when it imposes
 * nothing (not a paid period, or the period is still running).
 */
export const paidPeriodPlan = (tenant, now = Date.now()) => {
  if (!tenant || tenant.status === 'TRIAL' || !tenant.plan_paid_until) return null;
  const until = new Date(tenant.plan_paid_until).getTime();
  if (!Number.isFinite(until) || now < until) return null;
  if (now >= until + PLAN_GRACE_DAYS * DAY_MS) return 'FREE';
  const next = String(tenant.plan_after_period || '').toUpperCase();
  if (!next) return null; // in grace: keeps its plan
  return PLANS[next] && next !== 'STARTER' ? next : 'FREE';
};

/**
 * The plan a tenant should actually be gated on, which is not always the plan
 * stored on the row.
 *
 *  · Not on trial -> exactly what they pay for. A paying customer is never
 *    touched by any of this; FUTURE DISPO is status ACTIVE and unaffected.
 *  · On trial, still running -> the BETTER of their stored plan and the trial
 *    grant. Taking the better of the two matters: some early signups were
 *    written straight to ENTERPRISE, and resolving them down to PRO would be
 *    taking away access they already have.
 *  · On trial, lapsed past grace -> FREE. They keep every row of their data;
 *    only the modules close.
 */
export const effectivePlan = (tenant) => {
  const stored = String(tenant?.plan || 'FREE').toUpperCase();
  const known = PLANS[stored] ? stored : 'FREE';
  const paid = paidPeriodPlan(tenant);
  if (paid) return paid;
  if (tenant?.status !== 'TRIAL' || !tenant?.trial_end_date) return known;

  if (isTrialLapsed(tenant)) return 'FREE';

  return (PLAN_ORDER[TRIAL_PLAN] ?? 0) > (PLAN_ORDER[known] ?? 0) ? TRIAL_PLAN : known;
};

// ── Payroll on Growth, grandfathered ─────────────────────────────────────────
//
// Payroll moved from Growth to Pro. A Growth shop that already used it must not
// lose its own pay records in the middle of a year it paid for, so it keeps
// payroll while: its plan in effect is GROWTH, its paid period
// (plan_paid_until) has not ended, the sunset has not passed (a Growth renewal
// does not keep it for ever), and it has a pay run or attendance row created
// before the cut-over. The last part needs the shop's rows, so the server
// answers it (payroll_grandfathered(), migration 20270180); this is the part
// the client can tell from the tenant row alone. Both dates mirror the SQL.

/** Payroll rows created before this keep a Growth shop on payroll. */
export const PAYROLL_CUTOVER = '2026-12-15T00:00:00Z';

/** No Growth shop keeps payroll past this, whatever it renews. */
export const PAYROLL_GRANDFATHER_UNTIL = '2027-12-15T00:00:00Z';

/**
 * True when this tenant COULD still keep payroll on Growth: the plan in effect
 * is GROWTH, its paid period is running and the sunset has not passed. Whether
 * it actually does also depends on it having used payroll before the cut-over,
 * which only the server can see.
 */
export const mayKeepPayroll = (tenant, now = Date.now()) => {
  if (!tenant || effectivePlan(tenant) !== 'GROWTH') return false;
  const paidUntil = tenant.plan_paid_until ? new Date(tenant.plan_paid_until).getTime() : NaN;
  if (!Number.isFinite(paidUntil) || paidUntil <= now) return false;
  return now < new Date(PAYROLL_GRANDFATHER_UNTIL).getTime();
};

/**
 * Module gate for a tenant, with the payroll grandfather rule.
 *
 * `payrollKept` is the server's answer to payroll_grandfathered(): true, false,
 * or null while not known yet (loading, offline, error). Unknown is treated as
 * yes for a shop that may keep payroll: the server still refuses every payroll
 * write it should not take, and showing an "Upgrade" wall to a shop that paid
 * for payroll, because a request was slow, is the worse mistake.
 */
export const tenantHasModule = (tenant, moduleKey, { payrollKept = null, now = Date.now() } = {}) => {
  if (isModuleAvailable(effectivePlan(tenant), moduleKey)) return true;
  if (moduleKey !== 'payroll' || !mayKeepPayroll(tenant, now)) return false;
  return payrollKept !== false;
};

/**
 * What the banner should say, or null when there is nothing to say. Returned as
 * data rather than a string so the wording lives with the UI.
 */
export const trialNotice = (tenant) => {
  const left = trialDaysLeft(tenant);
  if (left === null) return null;
  if (isTrialLapsed(tenant)) return { kind: 'LAPSED', daysLeft: left, plan: 'FREE' };
  if (left <= 0) {
    const ends = new Date(tenant.trial_end_date).getTime();
    const from = Math.max(ends, new Date(TRIAL_ENFORCEMENT_START).getTime());
    const graceLeft = Math.ceil((from + TRIAL_GRACE_DAYS * 86400000 - Date.now()) / 86400000);
    return { kind: 'GRACE', daysLeft: left, graceLeft };
  }
  if (left <= 7) return { kind: 'ENDING', daysLeft: left };
  return { kind: 'ACTIVE', daysLeft: left };
};

