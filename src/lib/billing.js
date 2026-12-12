/**
 * What a subscription means to the person looking at Settings.
 *
 * Pure, so the rules can be tested rather than only observed by buying a
 * plan — the same reason itemForm.js and reportPeriods.js exist. Billing is
 * the worst possible place to find out a rule was wrong by trying it.
 *
 * The ENTITLEMENT decision is not here. That lives in
 * apply_subscription_event() in the database, because the client must never
 * be the thing that decides which plan someone is on. This file only decides
 * what to SAY about a state the server already settled.
 */

/**
 * Plans a shop can buy without talking to anyone.
 *
 * ENTERPRISE joined this list when it stopped being "Custom" and got a
 * published price (Rs 7,999/yr, Dec 2026). A tier with a number on the
 * pricing page and no checkout behind it is worse than either one alone.
 */
export const SELF_SERVE_PLANS = ['GROWTH', 'PRO', 'ENTERPRISE'];

/**
 * Razorpay's subscription states, in the terms a shopkeeper uses.
 *
 * `pending` deserves the care: a charge failed and Razorpay is still
 * retrying. It is NOT cancelled, the plan is NOT lost, and saying so wrongly
 * is how a failed card becomes a lost customer. The database agrees — it
 * refuses to downgrade on pending.
 */
export const SUBSCRIPTION_STATES = {
  created:       { label: 'Not started',      tone: 'muted',  active: false },
  authenticated: { label: 'Payment approved', tone: 'ok',     active: true  },
  active:        { label: 'Active',           tone: 'ok',     active: true  },
  pending:       { label: 'Payment retrying', tone: 'warn',   active: true  },
  halted:        { label: 'Payment failed',   tone: 'bad',    active: false },
  cancelled:     { label: 'Cancelled',        tone: 'muted',  active: false },
  completed:     { label: 'Finished',         tone: 'muted',  active: false },
  expired:       { label: 'Expired',          tone: 'muted',  active: false },
};

export const describeSubscription = (status) =>
  SUBSCRIPTION_STATES[String(status || '').toLowerCase()]
  ?? { label: 'Unknown', tone: 'muted', active: false };

/** True while the shop should still have what it paid for. */
export const isEntitled = (status) => describeSubscription(status).active;

/**
 * Can this person start a subscription?
 *
 * Buying a plan puts a recurring bill on the business, so it is an owner's
 * decision. The edge function enforces this too — this is only so the button
 * is not offered to someone who will be refused.
 */
export const canManageBilling = (role) => ['OWNER', 'ADMIN'].includes(String(role || '').toUpperCase());

/**
 * What the upgrade control should say.
 *
 * Every paid plan now has a published price, so every paid plan gets a
 * checkout. ENTERPRISE used to be the exception -- priced per customer, so a
 * Buy button would have promised a number nobody had agreed. It now carries
 * Rs 7,999/yr on the pricing page, which is that agreement.
 *
 * The checkout still needs a billing_plan_map row per plan; without one the
 * edge function refuses, which is the correct failure and not this file's
 * decision to make.
 */
export function upgradeAction({ plan, currentPlan, role }) {
  if (!canManageBilling(role)) return { kind: 'hidden' };
  if (plan === currentPlan)     return { kind: 'current', label: 'Current plan' };
  if (plan === 'FREE')          return { kind: 'none' };
  return { kind: 'checkout', label: `Upgrade to ${plan[0]}${plan.slice(1).toLowerCase()}` };
}

/** Renewal date as a shopkeeper would read it, or null when there is none. */
export function renewalText(periodEnd) {
  if (!periodEnd) return null;
  const d = new Date(periodEnd);
  if (Number.isNaN(d.getTime())) return null;
  return d.toLocaleDateString('en-IN', { day: 'numeric', month: 'long', year: 'numeric' });
}

/**
 * Online payment (pay once for a year, Razorpay Orders).
 *
 * Whether a shop sees a Pay button is the SERVER's call, per shop: the
 * create-order function answers { action: 'availability' } from its mode and
 * BILLING_TEST_TENANTS allow-list (test keys: listed shops only; live: every
 * owner). VITE_ONLINE_PAYMENT=off is a build-wide kill switch on top of that;
 * unset or anything else defers to the server.
 */
export const onlinePaymentSwitchedOff = (env = import.meta.env) =>
  String(env?.VITE_ONLINE_PAYMENT ?? '').trim().toLowerCase() === 'off';

/**
 * May this signed-in person pay for a plan? Only the shop's OWNER; the
 * create-order function enforces the same rule (billing_order_terms).
 */
export const canBuyPlan = (roles) =>
  Array.isArray(roles) && roles.some((r) => String(r).toUpperCase() === 'OWNER');

/** Paise -> "₹2,999.00". */
export const rupeesText = (paise) =>
  `₹${(Number(paise || 0) / 100).toLocaleString('en-IN', { minimumFractionDigits: 2, maximumFractionDigits: 2 })}`;

// ── Changing plan (migration 20270181) ──────────────────────────────────────
// The PRICE of a change is the server's (get_plan_quote / create-order, the
// same _billing_quote rule). These only decide what to SAY about it.

const RANK = { FREE: 0, STARTER: 1, GROWTH: 1, PRO: 2, ENTERPRISE: 3 };
const planKey = (p) => {
  const k = String(p || 'FREE').toUpperCase();
  return k === 'STARTER' ? 'GROWTH' : k;
};

/** "12 Dec 2027", or null. */
export function shortDate(at) {
  if (!at) return null;
  const d = new Date(at);
  if (Number.isNaN(d.getTime())) return null;
  return d.toLocaleDateString('en-IN', { day: 'numeric', month: 'short', year: 'numeric', timeZone: 'Asia/Kolkata' });
}

/** Paise -> "₹1,503" (the quote is always whole rupees). */
export const wholeRupees = (paise) =>
  `₹${Math.round(Number(paise || 0) / 100).toLocaleString('en-IN')}`;

/** True while a paid (online) period is running for this shop. */
export function paidPeriodRunning(tenant, now = Date.now()) {
  if (!tenant || tenant.status === 'TRIAL' || !tenant.plan_paid_until) return false;
  const t = new Date(tenant.plan_paid_until).getTime();
  return Number.isFinite(t) && t > now && planKey(tenant.plan) !== 'FREE';
}

/**
 * What the button next to `target` should do, before asking the server:
 *   renew | upgrade | buy      -> get a quote, then pay
 *   schedule                   -> a lower plan while a paid period runs:
 *                                 change when the period ends (no payment)
 *   scheduled                  -> that change is already chosen
 *   contact                    -> lower than a plan set up by hand
 * The server has the last word (it refuses what this would not offer).
 */
export function changeAction(target, tenant, now = Date.now()) {
  const to = planKey(target);
  const cur = planKey(tenant?.plan);
  const running = paidPeriodRunning(tenant, now);
  const trial = tenant?.status === 'TRIAL';
  if (running) {
    if (to === cur) return 'renew';
    if (RANK[to] > RANK[cur]) return 'upgrade';
    return planKey(tenant?.plan_after_period) === to && tenant?.plan_after_period ? 'scheduled' : 'schedule';
  }
  if (!trial && !tenant?.plan_paid_until && cur !== 'FREE' && RANK[to] < RANK[cur]) return 'contact';
  return 'buy';
}

/**
 * The plain line for a scheduled change, or null:
 * "Your Pro plan continues until 12 Dec 2027, then changes to Growth."
 */
export function scheduledChangeText(tenant, labelOf = (p) => p) {
  if (!tenant?.plan_after_period || !tenant?.plan_paid_until) return null;
  const from = labelOf(planKey(tenant.plan));
  const to = planKey(tenant.plan_after_period);
  const when = shortDate(tenant.plan_paid_until);
  if (to === 'FREE') return `Your ${from} plan continues until ${when}, then moves to Free.`;
  return `Your ${from} plan continues until ${when}, then changes to ${labelOf(to)}. Pay for ${labelOf(to)} then to keep it.`;
}

/** Why the server would not sell a plan online, in plain words. */
export const REFUSED_TEXT = {
  DOWNGRADE_SCHEDULE: 'Your current plan is paid for. Choose a lower plan to start when your paid period ends.',
  MANAGED_PLAN: 'Your plan was set up with us. Contact us to change it.',
};

/**
 * The breakdown shown before paying, from the server's quote.
 * Returns { rows: [{ label, value, strong? }], note, payPaise } or null.
 * Upgrade rows add up: new part - credit = pay now.
 */
export function quoteLines(q, labelOf = (p) => p) {
  if (!q || q.refused || q.amount_paise == null) return null;
  const to = labelOf(planKey(q.plan));
  const rows = [{ label: `${to} plan`, value: `${wholeRupees(q.list_price_paise)} a year` }];
  let note;
  if (q.kind === 'upgrade') {
    const days = Number(q.days_left || 0);
    rows.push({ label: `${to} for the ${days} day${days === 1 ? '' : 's'} left`, value: wholeRupees(q.new_part_paise) });
    rows.push({ label: `Credit for ${labelOf(planKey(q.from_plan))} already paid`, value: `−${wholeRupees(q.credit_paise)}` });
    note = 'Your paid-until date stays the same.';
    if (q.minimum_applied) note += ' ₹1 is the smallest payment Razorpay takes.';
  } else if (q.kind === 'renew') {
    note = 'Adds one year after your current paid-until date.';
  } else {
    note = 'One year from the day you pay.';
  }
  rows.push({ label: 'Pay now', value: wholeRupees(q.amount_paise), strong: true });
  rows.push({ label: 'Valid until', value: shortDate(q.valid_until) || '—' });
  return { rows, note, payPaise: Number(q.amount_paise) };
}

// ── Paid but not applied (migration 20270182) ───────────────────────────────
// A payment that bought nothing (another tab paid first, the plan changed) is
// refunded in full by the server. These only decide what to SAY about it.

const timeOf = (v) => {
  if (v == null || v === '') return null;
  const t = new Date(v).getTime();
  return Number.isFinite(t) ? t : String(v);
};

/**
 * Did the price or what it buys change between the quote the customer saw
 * and the one create-order just priced the order on? If so, do not open
 * Razorpay: show the new price first.
 */
export function quoteChanged(shown, fresh) {
  if (!shown || !fresh) return false;
  return Number(shown.amount_paise) !== Number(fresh.amount_paise)
    || String(shown.kind ?? '') !== String(fresh.kind ?? '')
    || planKey(shown.plan) !== planKey(fresh.plan)
    || (shown.from_plan !== undefined && fresh.from_plan !== undefined
        && planKey(shown.from_plan) !== planKey(fresh.from_plan))
    // valid_until is NOT compared: for a new year it is "one year from now"
    // and moves by the second. The state it was priced on is what matters.
    || (shown.from_paid_until !== undefined && fresh.from_paid_until !== undefined
        && timeOf(shown.from_paid_until) !== timeOf(fresh.from_paid_until));
}

export const QUOTE_CHANGED_TEXT =
  'Your plan changed since this price was shown. Check the new price and pay again if you still want it.';

/**
 * After a payment that was not applied: the server's plain message, then the
 * plan the shop is on now.
 */
export function notAppliedText(r, labelOf = (p) => p) {
  const base = r?.message || 'This payment was not needed. It is being refunded in full to the same payment method.';
  if (!r?.plan) return base;
  const until = shortDate(r.planPaidUntil);
  return `${base} You are on ${labelOf(planKey(r.plan))}${until ? `, paid until ${until}` : ''}.`;
}

/**
 * The line on Plan & billing for refunds still on their way, or null.
 * rows: the shop's own billing_refunds rows (amount_paise, status).
 */
export function refundNoteText(rows) {
  const open = (rows || []).filter((r) => r && r.status !== 'processed');
  if (!open.length) return null;
  const total = open.reduce((a, r) => a + Number(r.amount_paise || 0), 0);
  const one = open.length === 1;
  const what = one ? `A payment of ${wholeRupees(total)} was` : `${open.length} payments (${wholeRupees(total)} in all) were`;
  if (open.some((r) => r.status === 'manual')) {
    return `${what} not needed. We are refunding ${one ? 'it' : 'them'} by hand to the same payment method; contact us if you have a question.`;
  }
  return `${what} not needed because your plan had already changed. ${one ? 'It is' : 'They are'} being refunded in full to the same payment method.`;
}
