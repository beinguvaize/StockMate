/**
 * One pay run, worked out in one place.
 *
 * This is the calculation the Payroll page used to hold inside a component
 * (buildPayRunItems and four attendance helpers). It lives here, free of React,
 * so the web page, the phone and the server function all cost a run with the
 * same code instead of three copies that drift.
 *
 * The rules, as the owner approved them on the phone mockup (23-26 Nov 2026).
 * They are web's existing rules plus three additions:
 *
 *   Pay type belongs to the employee: MONTHLY salary, WEEKLY salary, DAILY rate.
 *   Period belongs to the run: any window [from, to] -- a month, a week, or
 *   custom dates down to a single day.
 *
 *   Salaried (MONTHLY / WEEKLY): full pay for the window, less only days MARKED
 *   Absent (one day) or Half day (half). Unmarked days, Leave and Sick are paid.
 *   See monthlyPay.js for why absence is never inferred.
 *
 *   Day rate (DAILY): paid for days worked. Present pays the day's rate, Half
 *   day pays half. Leave, Sick and Absent pay nothing. A day can carry its own
 *   rate.
 *
 *   Already paid: whatever earlier runs paid for the days in this window is
 *   taken off, so running twice does not pay twice.
 *
 *   NEW  Sick is its own mark, counted apart from Leave.
 *   NEW  Paid leave allowed per month (salaried staff): a count and a warning
 *        when it is exceeded. It never changes pay -- the owner decides.
 *   NEW  Staff set to On leave are listed but left out of the run unless the
 *        owner switches them in.
 */

import { salariedBasePay } from './monthlyPay.js';
import { coveredForWindow, statutoryMonths } from './payrollPeriods.js';
import { statutoryDeductions } from './statutory.js';

const up = (v) => String(v || '').toUpperCase();
const num = (v) => {
  const n = Number(v);
  return Number.isFinite(n) ? n : 0;
};

/** Every mark the attendance grid can hold, in the order the phone shows them. */
export const ATTENDANCE_MARKS = ['PRESENT', 'HALF_DAY', 'LEAVE', 'SICK', 'ABSENT'];

/** What a day is worth to someone paid by the day. Unlisted marks are worth 0. */
export const WORKED_WEIGHT = { PRESENT: 1, HALF_DAY: 0.5, OT: 1 };

/** DAILY (and the retired HOURLY) are paid for days worked, not a salary. */
export const isDayRate = (payType) => ['DAILY', 'HOURLY'].includes(up(payType));

/** Staff who are still employed: paid in a run, or listed as on leave. */
export const isOnLeave = (employee) => up(employee?.status) === 'ON_LEAVE';
export const isActive = (employee) => up(employee?.status) === 'ACTIVE';

const inWindow = (day, from, to) => day >= from && day <= to;

/**
 * How many of each mark one employee has in [from, to].
 * `days` is that employee's slice of the attendance map:
 * { 'YYYY-MM-DD': { status, custom_rate } }.
 */
export function markCounts(days = {}, from, to) {
  const out = { present: 0, halfDay: 0, leave: 0, sick: 0, absent: 0, worked: 0 };
  for (const [day, a] of Object.entries(days || {})) {
    if (!inWindow(day, from, to)) continue;
    const s = up(a?.status);
    if (s === 'PRESENT' || s === 'OT') out.present += 1;
    else if (s === 'HALF_DAY') out.halfDay += 1;
    else if (s === 'LEAVE') out.leave += 1;
    else if (s === 'SICK') out.sick += 1;
    else if (s === 'ABSENT') out.absent += 1;
    out.worked += WORKED_WEIGHT[s] || 0;
  }
  return out;
}

/** Day-rate wage for [from, to]: each worked day at its own rate if it has one. */
export function dayRateWage(days = {}, defaultRate, from, to) {
  let total = 0;
  for (const [day, a] of Object.entries(days || {})) {
    if (!inWindow(day, from, to)) continue;
    const weight = WORKED_WEIGHT[up(a?.status)] || 0;
    const rate = a?.custom_rate != null ? num(a.custom_rate) : num(defaultRate);
    total += weight * rate;
  }
  return total;
}

/**
 * The wage of each worked day in [from, to], for a day-rate line to record as
 * `dayPay`. A later run over some of the same days nets exactly the wage of
 * those days (payrollPeriods.paidForWindow) instead of an even share.
 */
export function dayPayOf(days = {}, defaultRate, from, to) {
  const out = {};
  for (const day of Object.keys(days || {}).sort()) {
    if (!inWindow(day, from, to)) continue;
    const a = days[day];
    const weight = WORKED_WEIGHT[up(a?.status)] || 0;
    const rate = a?.custom_rate != null ? num(a.custom_rate) : num(defaultRate);
    const wage = weight * rate;
    if (wage > 0) out[day] = wage;
  }
  return out;
}

/** First and last day of the calendar month a date falls in. */
function monthOf(dateISO) {
  const [y, m] = String(dateISO).split('-').map(Number);
  const last = new Date(y, m, 0).getDate();
  const mm = String(m).padStart(2, '0');
  return { from: `${y}-${mm}-01`, to: `${y}-${mm}-${String(last).padStart(2, '0')}` };
}

/**
 * Paid leave used against the month's allowance.
 *
 * Counted over the whole calendar month the run ENDS in, not just the run's
 * window: "2 days a month" is a monthly promise, and a week-long run that saw
 * only one of three leave days would never warn. `allowed` of 0 or less means
 * no allowance is set, so nothing is ever "exceeded".
 */
export function leaveUse({ days = {}, to, allowed } = {}) {
  const limit = Math.max(0, Math.floor(num(allowed)));
  if (!to) return { used: 0, allowed: limit, exceeded: false, over: 0 };
  const month = monthOf(to);
  const used = markCounts(days, month.from, month.to).leave;
  const over = limit > 0 ? Math.max(0, used - limit) : 0;
  return { used, allowed: limit, exceeded: over > 0, over };
}

/**
 * Statutory lines less what earlier runs already deducted for the same days:
 * by label first, then any earlier total saved without lines ('*') spread
 * over what is left in proportion. A line brought to 0 is left out. Never
 * below 0: more already deducted than due is not refunded here.
 */
export function netStatutory(lines = [], already = {}) {
  const left = { ...(already || {}) };
  const out = lines.map((l) => {
    const take = Math.min(l.amount, Math.max(0, num(left[l.label])));
    left[l.label] = num(left[l.label]) - take;
    return { ...l, amount: l.amount - take };
  });
  // A total saved without lines: spread over the lines in proportion to
  // what is left on each (whole rupees, largest remainder; exact total).
  const pool = out.reduce((t, l) => t + l.amount, 0);
  const rest = Math.min(pool, Math.max(0, Math.round(num(left['*']))));
  if (rest > 0) {
    const shares = out.map((l, i) => ({ i, raw: (rest * l.amount) / pool }));
    let given = 0;
    for (const s of shares) { s.take = Math.floor(s.raw); given += s.take; }
    shares.sort((a, b) => (b.raw - b.take) - (a.raw - a.take) || a.i - b.i);
    for (const s of shares) { if (given >= rest) break; if (s.take < out[s.i].amount) { s.take += 1; given += 1; } }
    for (const s of shares) out[s.i].amount -= s.take;
  }
  return out.filter((l) => l.amount > 0);
}

/** Statutory lines of several months as one list: amounts summed by label. */
export function mergeLines(perMonth = []) {
  const byLabel = new Map();
  for (const lines of perMonth) {
    for (const l of lines || []) {
      const had = byLabel.get(l.label);
      byLabel.set(l.label, had ? { ...had, amount: had.amount + l.amount } : { ...l });
    }
  }
  return [...byLabel.values()].filter((l) => l.amount > 0);
}

/** Net pay from a line's parts. One formula for every pay type. */
export function netOf(item) {
  // statutoryTotal must stay in this sum: leaving it out once meant editing a
  // bonus silently added the statutory deduction back to the payout.
  const net = num(item.basePay) + num(item.overtime) + num(item.commission)
            + num(item.bonus) - num(item.deductions) - num(item.alreadyPaid)
            - num(item.statutoryTotal);
  return Math.max(0, Math.round(net));
}

/**
 * One employee's line in a run.
 *
 * `records` are the earlier pay runs (for "already paid"); `adjust` carries the
 * owner's bonus / deductions / overtime / commission for this line.
 */
export function payRunItem({ employee, days = {}, from, to, records = [], adjust = {} } = {}) {
  const emp = employee || {};
  const payType = emp.pay_type || emp.payType;
  const dayRate = isDayRate(payType);
  const counts = markCounts(days, from, to);

  const salaried = dayRate ? null : salariedBasePay({
    salary: num(emp.salary) || num(emp.basePay),
    payType,
    from, to, days,
  });
  const basePay = dayRate
    ? Math.round(dayRateWage(days, emp.daily_rate ?? emp.dailyRate, from, to))
    : salaried.basePay;

  const covered = coveredForWindow({ from, to, employeeId: emp.id, records });
  const alreadyPaid = covered.base;

  // Worked out in the run, not when a slip is printed: the run writes a salary
  // expense of exactly netPay and that expense posts to the ledger.
  //
  // PROPOSAL (statutory per calendar month): for each calendar month the run
  // touches, statutory due on the month-to-date wage less what earlier live
  // runs already deducted in that month (never below 0). A whole-month run
  // with no earlier run is exactly the month's figure, as before.
  const statutoryConfig = {
    epf: !!emp.epf_enabled,
    epfOnFullWage: !!emp.epf_on_full_wage,
    esi: !!emp.esi_enabled,
    professionalTaxState: emp.professional_tax_state || null,
    tdsMonthly: num(emp.tds_monthly),
  };
  const dayPay = dayRate ? dayPayOf(days, emp.daily_rate ?? emp.dailyRate, from, to) : null;
  const months = statutoryMonths({ from, to, employeeId: emp.id, records, run: { basePay, ...(dayPay ? { dayPay } : {}) } });
  const statutoryLines = mergeLines(months.map((mo) =>
    netStatutory(statutoryDeductions({ gross: mo.wage, basic: mo.wage, config: statutoryConfig }), mo.already)));
  const statutoryTotal = Math.round(statutoryLines.reduce((t, l) => t + l.amount, 0));

  // Leave allowance applies to salaried staff: day-rate staff are simply not
  // paid for a day off, so there is nothing to allow.
  const leave = dayRate
    ? { used: counts.leave, allowed: 0, exceeded: false, over: 0 }
    : leaveUse({ days, to, allowed: emp.paid_leave_per_month ?? emp.paidLeavePerMonth });

  const item = {
    employeeId:   emp.id,
    employeeName: emp.name,
    department:   emp.department,
    payType,
    daysWorked:   dayRate ? counts.worked : null,
    // Day-rate only: which days the base pay was for (see dayPayOf).
    ...(dayRate ? { dayPay: dayPayOf(days, emp.daily_rate ?? emp.dailyRate, from, to) } : {}),
    dailyRate:    num(emp.daily_rate ?? emp.dailyRate),
    basePay,
    salary:       salaried ? salaried.salary : null,
    lopDays:      salaried ? salaried.lopDays : null,
    lopAmount:    salaried ? salaried.lopAmount : null,
    periodDays:   salaried ? salaried.periodDays : null,
    cycleDays:    salaried ? salaried.cycleDays : null,
    alreadyPaid,
    statutoryLines,
    statutoryTotal,
    // The three additions. Counts only; none of them changes basePay.
    leaveDays:     counts.leave,
    sickDays:      counts.sick,
    leaveUsed:     leave.used,
    leaveAllowed:  leave.allowed,
    leaveExceeded: leave.exceeded,
    onLeave:       isOnLeave(emp),
    overtime:     num(adjust.overtime),
    commission:   num(adjust.commission),
    bonus:        num(adjust.bonus),
    deductions:   num(adjust.deductions),
  };
  item.netPay = netOf(item);
  return item;
}

/** Totals a run stores beside its lines. */
export function payRunTotals(items = []) {
  const sum = (k) => items.reduce((t, i) => t + num(i[k]), 0);
  return {
    totalBase: sum('basePay'),
    totalNet: sum('netPay'),
    totalOvertime: sum('overtime'),
    totalCommission: sum('commission'),
    totalBonus: sum('bonus'),
    totalDeductions: sum('deductions'),
  };
}

/**
 * The whole run for a window.
 *
 * `items` are the lines that will be paid: every ACTIVE employee, plus any
 * ON_LEAVE employee whose id is in `includeOnLeave`. `held` are the on-leave
 * staff left out -- costed the same way, so the screen can show what switching
 * one in would add. Inactive staff appear in neither.
 *
 * `attendance` is { employeeId: { 'YYYY-MM-DD': { status, custom_rate } } }.
 * `adjustments` is { employeeId: { bonus, deductions, overtime, commission } }.
 */
export function buildPayRun({
  employees = [], attendance = {}, records = [], from, to,
  includeOnLeave = [], adjustments = {},
} = {}) {
  const switchedIn = new Set(includeOnLeave || []);
  const line = (emp) => payRunItem({
    employee: emp, days: attendance[emp.id], from, to, records,
    adjust: adjustments[emp.id],
  });

  const items = [];
  const held = [];
  for (const emp of employees || []) {
    if (isActive(emp)) items.push(line(emp));
    else if (isOnLeave(emp)) (switchedIn.has(emp.id) ? items : held).push(line(emp));
  }
  return { from, to, items, held, ...payRunTotals(items) };
}

export default buildPayRun;
