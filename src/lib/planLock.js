/**
 * "Plan ended" lock (server: migration 20270210). Pure helpers, no React.
 *
 * The lock is the SERVER's answer: get_plan_usage().locked, worked out from
 * the shop's plan state and the owner's switch. The web never works it out
 * from dates; the date on the poster is the server's plan_ended_on.
 *
 * While the switch is off (or the shop is exempt, or paid up) `locked` is
 * false and nothing on screen changes.
 */
import { PLANS } from './tenancy';

/** What the lock needs from a get_plan_usage answer. Missing answer = not locked. */
export function lockFromUsage(usage) {
  return {
    locked: usage?.locked === true,
    planState: usage?.plan_state || null,
    planKind: usage?.plan_kind || null,
    endsAt: usage?.plan_ends_at || null,
    endedOn: usage?.plan_ended_on || null,
    lastPlan: normalisePlan(usage?.last_plan),
  };
}

/** GROWTH / PRO / ENTERPRISE; anything else (Free, unknown) is offered as Growth. */
export function normalisePlan(plan) {
  const k = String(plan || '').trim().toUpperCase();
  if (k === 'STARTER') return 'GROWTH';
  return ['GROWTH', 'PRO', 'ENTERPRISE'].includes(k) ? k : 'GROWTH';
}

/** '₹2,999/yr' -> 2999 */
export function yearlyRupees(plan) {
  const raw = PLANS[normalisePlan(plan)]?.price || '';
  const n = Number(String(raw).replace(/[^0-9]/g, ''));
  return Number.isFinite(n) ? n : 0;
}

const inr = (n) => `₹${Math.round(n).toLocaleString('en-IN')}`;

/**
 * The poster's plan block. The price shown is the price paid: the plan price,
 * no GST line (owner, 16 Dec 2026).
 */
export function planOffer(plan) {
  const key = normalisePlan(plan);
  const p = PLANS[key];
  const yearly = yearlyRupees(key);
  const users = p.maxUsers === -1 ? 'Unlimited users' : p.maxUsers === 1 ? '1 user' : `${p.maxUsers} users`;
  const bills = p.maxInvoices === -1 ? 'unlimited bills' : `${p.maxInvoices.toLocaleString('en-IN')} bills a month`;
  return {
    plan: key,
    label: p.label,
    summary: `${users} · ${bills}`,
    price: inr(yearly),
    perDay: yearly > 0 ? `About ${inr(yearly / 365)} a day` : null,
  };
}

/** '14 Dec' from the server's date (India time). Empty when unknown. */
export function endedOnText(iso) {
  if (!iso) return '';
  const d = new Date(iso);
  if (Number.isNaN(d.getTime())) return '';
  return d.toLocaleDateString('en-IN', { day: 'numeric', month: 'short', timeZone: 'Asia/Kolkata' });
}

/** The kicker line: 'Your plan ended on 14 Dec' (or without a date). */
export function endedLine(iso) {
  const day = endedOnText(iso);
  return day ? `Your plan ended on ${day}` : 'Your plan has ended';
}

// ── a refusal that still arrives (stale state) ─────────────────────────────
export const PLAN_ENDED_EVENT = 'bookledger:plan-ended';
/** A payment for this shop completed: the lock is read again at once. */
export const PLAN_PAID_EVENT = 'bookledger:plan-paid';

/** Tell the app a payment completed. Safe outside a browser. */
export function announcePlanPaid() {
  if (typeof window !== 'undefined' && typeof window.dispatchEvent === 'function'
      && typeof CustomEvent === 'function') {
    window.dispatchEvent(new CustomEvent(PLAN_PAID_EVENT));
  }
}

/**
 * The refusal a Save gets on the screen while the shop is locked, without
 * asking the server: the same tag and code as the server's (20270210), so
 * every screen shows it as the definite "Not saved" it is and keeps the form.
 */
export function planEndedError() {
  return Object.assign(new Error('PLAN_ENDED: Your plan has ended. Renew it to make new entries.'), { code: 'P0001', local: true });
}

/** Does this error (or text) carry the server's PLAN_ENDED refusal? */
export function isPlanEndedError(err) {
  if (!err) return false;
  const text = typeof err === 'string' ? err
    : [err.message, err.details, err.hint, err.code].filter(Boolean).join(' ');
  return /PLAN_ENDED|PLAN-03/.test(text);
}

/**
 * Tell the app a PLAN-03 refusal arrived: the lock provider re-reads the
 * plan state and opens the renew poster instead of a raw error. Returns
 * whether it was one. Safe outside a browser.
 */
export function announcePlanEnded(err) {
  if (!isPlanEndedError(err)) return false;
  if (typeof window !== 'undefined' && typeof window.dispatchEvent === 'function'
      && typeof CustomEvent === 'function') {
    window.dispatchEvent(new CustomEvent(PLAN_ENDED_EVENT));
  }
  return true;
}

/**
 * Wrap an action so that, while locked, it opens the poster and does
 * NOTHING else (the action is not called, so nothing is started or queued).
 */
export function gateAction(locked, openPoster, fn) {
  return (...args) => {
    if (locked) {
      // A click/submit must not go on to do its default thing either.
      const ev = args[0];
      if (ev && typeof ev.preventDefault === 'function') ev.preventDefault();
      if (ev && typeof ev.stopPropagation === 'function') ev.stopPropagation();
      openPoster();
      return undefined;
    }
    return fn?.(...args);
  };
}

/**
 * The line shown for a few seconds once the lock drops after paying (frame 05):
 * "Pro plan active till 17 Dec 2027", or a plain line when the plan or the
 * paid-until date is not known yet.
 */
export function renewedText(tenant) {
  const plan = PLANS[String(tenant?.plan || '').toUpperCase()]?.label;
  const t = tenant?.plan_paid_until ? new Date(tenant.plan_paid_until) : null;
  const till = t && !Number.isNaN(t.getTime())
    ? t.toLocaleDateString('en-IN', { day: 'numeric', month: 'short', year: 'numeric', timeZone: 'Asia/Kolkata' })
    : null;
  return plan && till ? `${plan} plan active till ${till}` : 'Your plan is active again';
}

/**
 * "Renewing gives you back" tiles for the plan on offer. Every line must be
 * true of that plan: the bill line comes from PLANS.maxInvoices (Growth has a
 * monthly cap, Pro and Enterprise none); backups run weekly and are kept 90
 * days (db-backup.yml), so no "daily" claim.
 */
export function posterBenefits(plan) {
  const cap = PLANS[normalisePlan(plan)].maxInvoices;
  return [
    { key: 'bills', title: cap === -1 ? 'Unlimited GST bills' : `${cap.toLocaleString('en-IN')} GST bills a month`, sub: 'Sales and invoices' },
    { key: 'stock', title: 'Stock & purchases', sub: 'Every item tracked' },
    { key: 'dues', title: 'Customer dues', sub: 'Collect and remind' },
    { key: 'gst', title: 'GST reports', sub: 'GSTR-1 and GSTR-3B' },
    { key: 'devices', title: 'Phone, PC and till', sub: 'Till works offline' },
    { key: 'backup', title: 'Backed up for you', sub: 'Weekly, kept 90 days' },
  ];
}

const countText = (n, one, many) => (n === -1 ? `unlimited ${many}` : n === 1 ? `1 ${one}` : `up to ${n} ${many}`);

/**
 * The renew picker's row text per plan, built from PLANS (modules, features,
 * limits) so it only names what the plan really has. Nothing unshipped (no
 * API access, no white-label).
 */
export function planRowText(plan) {
  const key = normalisePlan(plan);
  const p = PLANS[key];
  const users = countText(p.maxUsers, 'user', 'users');
  const has = (m) => p.modules.includes(m);
  const feat = (f) => p.features.includes(f);
  if (key === 'GROWTH') {
    const bills = p.maxInvoices === -1 ? 'unlimited bills' : `${p.maxInvoices.toLocaleString('en-IN')} bills a month`;
    return ['Purchases, suppliers and basic reports', users, bills].join(', ');
  }
  if (key === 'PRO') {
    const parts = [feat('reports_detailed') && 'Detailed reports', has('payroll') && (feat('reports_detailed') ? 'payroll' : 'Payroll'), feat('multi_location_inventory') && 'multi-location stock', feat('price_lists') && 'price lists', users];
    return parts.filter(Boolean).join(', ');
  }
  const parts = ['Everything in Pro', users, has('audit-log') && 'audit log', has('labels') && 'barcode labels'];
  return parts.filter(Boolean).join(', ');
}
