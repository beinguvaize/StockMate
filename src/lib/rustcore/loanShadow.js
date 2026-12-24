/**
 * The Rust core as a silent second opinion on a loan (Accounts): the monthly
 * instalment saved with a new loan, and how a repayment splits into interest
 * and principal (hooks/useAccounts: emiOf, loanStats; pay_loan_emi on the
 * server since 20270220, whose answer is what is compared). The interest is
 * saved as an expense, so it is in the P&L. The core has the same rule on exact
 * numbers (desktop-rs/core/src/loan.rs).
 *
 * Same promises and the same switch as shadow.js: the demo shop and the browser
 * flag only, fire and forget, never throws, shows nothing, changes nothing,
 * calls no server.
 */
import { shadowEnabled, runShadow, coreUsable, exactScaled } from './shadow';
import { browserStorage } from './flag';

const paise = (n) => Math.round((Number(n) || 0) * 100) || 0;
const asked = (v) => (Number(v) ? v : null); // the page reads nothing, or 0, as the instalment

/** The loan as the core's JSON, or { skip: reason }. */
export function toCoreLoan(loan, payments = [], amount = null) {
  const money = (v) => { const p = exactScaled(v || 0, 100); return p == null || p < 0 ? null : p; };
  const principal = money(loan?.loan_principal);
  if (principal == null) return { skip: 'principal' };
  const rate = String(Number(loan?.loan_rate) || 0);
  if (!/^\d{1,3}(\.\d{1,18})?$/.test(rate)) return { skip: 'rate' };
  const months = Number(loan?.loan_tenure_months) || 0;
  if (!Number.isInteger(months) || months < 0 || months > 600) return { skip: 'months' };
  const paid = (payments || []).map((p) => money(p?.amount));
  if (paid.includes(null)) return { skip: 'payment' };
  const out = { principal_paise: principal, rate_pct: rate, months, paid_paise: paid };
  if (asked(loan?.loan_emi)) {
    out.emi_paise = money(loan.loan_emi);
    if (out.emi_paise == null) return { skip: 'emi' };
  }
  if (asked(amount)) {
    out.asked_paise = money(amount);
    if (out.asked_paise == null) return { skip: 'payment' };
  }
  return { loan: out };
}

/**
 * @param saved  what the page worked out, rupees, any of { emi, outstanding,
 *               interest_paid, principal_paid, amount, interest, principal }
 */
export function compareLoan(core, mapped, saved) {
  if (mapped.skip) return { status: 'skipped', reason: mapped.skip };
  const reply = JSON.parse(core.loan_figures(JSON.stringify(mapped.loan)));
  if (reply?.ok !== true) return { status: 'core-error', error: reply?.error || null };
  const web = Object.fromEntries(Object.entries(saved).map(([k, v]) => [k, paise(v)]));
  const rust = Object.fromEntries(Object.keys(web).map((k) => [k, Number(reply.loan[k])]));
  const fields = Object.keys(web).filter((k) => web[k] !== rust[k]);
  if (!fields.length) return { status: 'same', fields, web, core: rust };
  // Interest of exactly 50 paise that the web's binary number put a hair below:
  // a rupee each time it happens, and the balance carries it on.
  const most = 100 * (mapped.loan.paid_paise.length + 1);
  const cls = fields.every((k) => Math.abs(web[k] - rust[k]) <= most) ? 'loan-half-rupee' : 'unexplained';
  return { status: 'different', fields, web, core: rust, cls };
}

/** Fire and forget: a loan account was saved (`saved.emi`), or a repayment. */
export function shadowLoan(tenantId, loan, payments, amount, saved, deps = {}) {
  try {
    const storage = 'storage' in deps ? deps.storage : browserStorage();
    if (!coreUsable() || !shadowEnabled(tenantId, storage)) return Promise.resolve({ status: 'off' });
    const mapped = toCoreLoan(loan, payments, amount); // copied now: numbers only
    return runShadow('loan', storage, deps, mapped.loan || mapped, (core) => compareLoan(core, mapped, saved));
  } catch {
    return Promise.resolve({ status: 'failed' });
  }
}
