/**
 * Whether a pay run's period has already been paid.
 *
 * Nothing stopped the same window being processed twice. August 2026 was run
 * for 2026-08-01/2026-08-08 at ₹7,200, and the attendance grid still showed
 * ₹7,200 payable under a button reading PROCESS AUGUST PAYROLL. A second press
 * would have inserted a second run and two more Salary expenses — and because
 * trg_expenses_post_ledger turns each expense into a money-OUT, the phantom
 * payout reaches DayBook, the P&L and the cash account balance.
 *
 * Periods are stored in two shapes, which is why this cannot be a string
 * compare: 'YYYY-MM' for a whole month, 'YYYY-MM-DD/YYYY-MM-DD' for a range.
 * '2026-08' and '2026-08-01/2026-08-08' overlap completely and share no prefix
 * a comparison would catch.
 */

import { iso, parseISO } from './reportPeriods';

/**
 * A stored period as { from, to }, or null if it is neither shape.
 *
 * Returns null rather than guessing: a period that cannot be read must not
 * silently become "no overlap", which would wave through the exact double
 * payment this exists to stop. Callers treat null as unknown, not as safe.
 */
export function parsePeriod(period) {
  const s = String(period || '').trim();

  if (s.includes('/')) {
    const [from, to] = s.split('/');
    const f = parseISO(from), t = parseISO(to);
    if (Number.isNaN(f.getTime()) || Number.isNaN(t.getTime())) return null;
    // Tolerate a reversed range rather than reporting no overlap for one.
    return t < f ? { from: iso(t), to: iso(f) } : { from: iso(f), to: iso(t) };
  }

  const m = s.match(/^(\d{4})-(\d{2})$/);
  if (m) {
    const y = Number(m[1]), mo = Number(m[2]);
    if (mo < 1 || mo > 12) return null;
    // Day 0 of the next month is the last day of this one, leap years included.
    return { from: iso(new Date(y, mo - 1, 1)), to: iso(new Date(y, mo, 0)) };
  }

  return null;
}

/** Do two { from, to } windows share any day? Inclusive at both ends. */
export function overlaps(a, b) {
  if (!a || !b) return false;
  return a.from <= b.to && b.from <= a.to;
}

/**
 * The runs already covering any part of `period`.
 *
 * Deleted runs are ignored — a reversed payout is not a reason to block. A run
 * whose own period cannot be parsed is treated as overlapping: better to ask
 * about a payout that turns out to be unrelated than to pay one twice.
 */
export function findOverlapping(period, records = [], { excludeId } = {}) {
  const target = parsePeriod(period);
  if (!target) return [];

  return (records || [])
    .filter(r => r && !r.deleted_at && r.id !== excludeId)
    .filter(r => {
      const p = parsePeriod(r.period);
      return p === null ? true : overlaps(target, p);
    });
}

/** '2026-08-01/2026-08-08' → '1 Aug – 8 Aug'; '2026-08' → 'August 2026'. */
export function describePeriod(period) {
  const s = String(period || '').trim();
  const p = parsePeriod(s);
  if (!p) return s;

  if (!s.includes('/')) {
    return parseISO(p.from).toLocaleString('default', { month: 'long', year: 'numeric' });
  }
  const fmt = (d) => {
    const x = parseISO(d);
    return `${x.getDate()} ${x.toLocaleString('default', { month: 'short' })}`;
  };
  return p.from === p.to ? fmt(p.from) : `${fmt(p.from)} – ${fmt(p.to)}`;
}

/**
 * The runs whose payout landed in this month.
 *
 * Attributed by the period's END date, which is exactly where `processPayroll`
 * dates the salary expense — so what the grid calls "already paid this month"
 * is the same money the month's P&L shows under Salary. Attributing by start,
 * or by any overlap, would let a run spanning a month boundary be counted in
 * two months at once.
 */
export function runsPaidInMonth(year, month1to12, records = []) {
  const key = `${year}-${String(month1to12).padStart(2, '0')}`;
  return (records || [])
    .filter(r => r && !r.deleted_at)
    .filter(r => {
      const p = parsePeriod(r.period);
      return p ? p.to.slice(0, 7) === key : false;
    });
}

/**
 * How much each employee has already been paid for this month → Map id → info.
 *
 * The grid showed a month-to-date wage and nothing else, so a month already
 * paid still read as ₹7,200 owing. This is what makes the difference visible.
 *
 * Days are NOT tracked per run — an item records `daysWorked`, not which days —
 * so this reports amounts and the windows they covered, and never claims a
 * particular cell was paid. If days were added inside a window after it was
 * paid, the wage will exceed the amount and the remainder shows as due, which
 * is the truthful answer.
 */
export function paidByEmployeeInMonth(year, month1to12, records = []) {
  const out = new Map();
  for (const r of runsPaidInMonth(year, month1to12, records)) {
    const window = parsePeriod(r.period);
    for (const item of r.items || []) {
      const id = item.employeeId;
      const net = Number(item.netPay || 0);
      if (!id || net <= 0) continue;   // a zero item is not a payment
      const prev = out.get(id) || { amount: 0, runs: [] };
      prev.amount += net;
      prev.runs.push({ id: r.id, period: r.period, window, amount: net, processed_at: r.processed_at });
      out.set(id, prev);
    }
  }
  return out;
}

/** Is every day of the given month covered by one already-processed run? */
export function monthIsPaid(year, month1to12, records = []) {
  const target = parsePeriod(`${year}-${String(month1to12).padStart(2, '0')}`);
  if (!target) return null;

  return (records || [])
    .filter(r => r && !r.deleted_at)
    .find(r => {
      const p = parsePeriod(r.period);
      return p && p.from <= target.from && p.to >= target.to;
    }) || null;
}

/**
 * What this employee has been paid so far in the month this run belongs to,
 * split into what came BEFORE this run and what this run itself pays.
 *
 * Daily wages here are paid in many small runs -- August alone holds five, of
 * one to four days each -- so a slip for a single day is nearly meaningless on
 * its own. "900" tells the worker nothing; "900 today, 6,300 already this
 * month, 7,200 for 8 days so far" is the thing they actually want to check.
 *
 * "Before" is decided on (processed_at, id), not processed_at alone: two runs
 * were processed on 15 Aug 2026, and a date-only comparison would either count
 * both as prior or neither, depending on sort stability. The id is the
 * tie-break so a slip always agrees with itself.
 *
 * This is NOT `alreadyPaid` on the run item. That figure only exists to stop an
 * OVERLAPPING window being paid twice, and it is null on every run here because
 * the periods are disjoint. This is the month's running total, overlap or not.
 */
export function monthToDate({ run, records = [], employeeId } = {}) {
  if (!run || !employeeId) return null;
  const window = parsePeriod(run.period);
  if (!window) return null;

  // Runs are attributed to the month their period ENDS in, matching where
  // processPayroll dates the salary expense.
  const end = parseISO(window.to);
  const year = end.getFullYear();
  const month = end.getMonth() + 1;

  // A MONTHLY slip's run is synthetic: it stands for several real runs and is
  // not itself in `records`. Without this the real run sharing its processed_at
  // matched neither "this run" nor "before it" and was dropped, so a month that
  // paid 7,200 reported 6,300. The same fault was fixed in yearToDate; this
  // copy was missed because monthToDate was not feeding a monthly slip then.
  const own = new Set([String(run.id), ...(run.sourceRunIds || []).map(String)]);

  const isBefore = (r) => {
    const a = String(r.processed_at || '');
    const b = String(run.processed_at || '');
    if (a !== b) return a < b;
    return String(r.id || '') < String(run.id || '');
  };

  const lineFor = (r) => (r.items || []).find(i => i.employeeId === employeeId);

  let priorAmount = 0, priorDays = 0;
  let thisAmount = 0, thisDays = 0;
  const payments = [];

  for (const r of runsPaidInMonth(year, month, records)) {
    const item = lineFor(r);
    if (!item) continue;
    const net = Number(item.netPay || 0);
    const days = Number(item.daysWorked || 0);

    if (own.has(String(r.id))) {
      thisAmount += net; thisDays += days;
    } else if (isBefore(r)) {
      priorAmount += net;
      priorDays += days;
      // A zero line is not a payment and does not belong in a list of them.
      if (net > 0) {
        payments.push({
          id: r.id,
          period: r.period,
          // What the money was FOR reads better on a slip than when it was
          // keyed in -- two of these runs were processed on the same day.
          label: describePeriod(r.period),
          paidOn: r.processed_at || null,
          amount: net,
          days,
        });
      }
    }
  }

  // Oldest first, so the list reads down the month.
  payments.sort((a, b) => String(a.paidOn || '').localeCompare(String(b.paidOn || '')));

  return {
    month: `${year}-${String(month).padStart(2, '0')}`,
    priorRuns: payments.length, priorAmount, priorDays,
    thisAmount, thisDays,
    payments,
    totalAmount: priorAmount + thisAmount,
    totalDays: priorDays + thisDays,
  };
}

/**
 * The Indian financial year containing a date: 1 April to 31 March.
 *
 * Not the calendar year. Every payroll figure that gets reported -- Form 16,
 * Form 24Q, the employee's own return -- is measured against this window, so a
 * year-to-date on a payslip that ran January to December would be the wrong
 * number for every purpose it exists to serve.
 */
export function financialYear(dateISO) {
  const d = parseISO(dateISO);
  if (Number.isNaN(d.getTime())) return null;
  // January, February and March belong to the year that STARTED the previous April.
  const startYear = d.getMonth() >= 3 ? d.getFullYear() : d.getFullYear() - 1;
  return {
    from: `${startYear}-04-01`,
    to: `${startYear + 1}-03-31`,
    label: `${startYear}-${String((startYear + 1) % 100).padStart(2, '0')}`,
  };
}

/**
 * What this employee has been paid so far in the financial year this run falls
 * in, split into what came before this run and what this run pays.
 *
 * Shares its "before" rule with monthToDate: (processed_at, id), because two
 * runs can be processed on the same day and a date-only comparison would count
 * both or neither.
 */
export function yearToDate({ run, records = [], employeeId } = {}) {
  if (!run || !employeeId) return null;
  const window = parsePeriod(run.period);
  if (!window) return null;

  const fy = financialYear(window.to);
  if (!fy) return null;

  // A MONTHLY slip's run is synthetic -- it stands for several real runs and is
  // not itself in `records`. Without this, the real run that shares its
  // processed_at matched neither "this run" nor "before it" and was dropped,
  // making year-to-date come out LOWER than the month it was printed on.
  const own = new Set([String(run.id), ...(run.sourceRunIds || []).map(String)]);

  const isBefore = (r) => {
    const a = String(r.processed_at || '');
    const b = String(run.processed_at || '');
    if (a !== b) return a < b;
    return String(r.id || '') < String(run.id || '');
  };

  let priorAmount = 0, priorDays = 0, thisAmount = 0, thisDays = 0;
  let grossEarnings = 0, deductions = 0, runs = 0;

  for (const r of records || []) {
    if (!r || r.deleted_at) continue;
    const w = parsePeriod(r.period);
    // A run belongs to the year its period ENDS in, matching where
    // processPayroll dates the salary expense.
    if (!w || w.to < fy.from || w.to > fy.to) continue;

    const item = (r.items || []).find(i => i.employeeId === employeeId);
    if (!item) continue;

    const net = Number(item.netPay || 0);
    const days = Number(item.daysWorked || 0);
    const gross = Number(item.basePay || 0) + Number(item.overtime || 0)
                + Number(item.commission || 0) + Number(item.bonus || 0);
    const ded = Number(item.deductions || 0) + Number(item.lopAmount || 0)
              + Number(item.alreadyPaid || 0);

    const isThis = own.has(String(r.id));
    if (isThis) { thisAmount += net; thisDays += days; }
    else if (isBefore(r)) { priorAmount += net; priorDays += days; }
    else continue;   // a later run is not "to date"

    if (net > 0 || isThis) runs += 1;
    grossEarnings += gross;
    deductions += ded;
  }

  return {
    year: fy.label, from: fy.from, to: fy.to,
    runs, priorAmount, priorDays, thisAmount, thisDays,
    grossEarnings, deductions,
    totalAmount: priorAmount + thisAmount,
    totalDays: priorDays + thisDays,
  };
}

/**
 * Every run of one month for one employee, collapsed into a single pay item.
 *
 * A payslip is a MONTHLY document even when the wage is daily. This shop pays
 * daily staff in many small runs -- August alone holds five, of one to four
 * days each -- and handing someone five separate slips for one month is not a
 * wage record they can use for rent, a loan or a visa. One slip per employee
 * per month, with the individual payments listed inside it.
 *
 * Returns a `run` and an `item` in exactly the shape buildPayslip already
 * takes, so the whole slip -- earnings lines, deductions, words, nil handling --
 * is reused rather than written a second time for the monthly case.
 */
export function monthlyPayItem({ year, month1to12, employeeId, records = [] } = {}) {
  if (!year || !month1to12 || !employeeId) return null;

  const runs = runsPaidInMonth(year, month1to12, records)
    .filter(r => (r.items || []).some(i => i.employeeId === employeeId))
    .sort((a, b) => String(a.processed_at || '').localeCompare(String(b.processed_at || '')));

  if (runs.length === 0) return null;

  const acc = {
    basePay: 0, overtime: 0, commission: 0, bonus: 0,
    deductions: 0, alreadyPaid: 0, lopAmount: 0, lopDays: 0,
    daysWorked: 0, netPay: 0,
  };
  const payments = [];
  let shape = null;

  for (const r of runs) {
    const it = (r.items || []).find(i => i.employeeId === employeeId);
    if (!it) continue;
    shape = shape || it;

    for (const k of Object.keys(acc)) acc[k] += Number(it[k] || 0);

    // A zero line is not a payment and does not belong in a list of them.
    if (Number(it.netPay || 0) > 0) {
      payments.push({
        id: r.id,
        period: r.period,
        label: describePeriod(r.period),
        paidOn: r.processed_at || null,
        amount: Number(it.netPay || 0),
        days: Number(it.daysWorked || 0),
      });
    }
  }

  const last = runs[runs.length - 1];
  const mm = String(month1to12).padStart(2, '0');

  return {
    // The month itself is the period. Its id carries the employee so two
    // employees' monthly slips are never keyed the same.
    run: {
      id: `${year}-${mm}:${employeeId}`,
      period: `${year}-${mm}`,
      processed_at: last.processed_at || null,
      // The runs behind it, so a caller can still reach the detail.
      sourceRunIds: runs.map(r => r.id),
    },
    item: {
      ...acc,
      employeeId,
      employeeName: shape?.employeeName || null,
      department: shape?.department || null,
      payType: shape?.payType || null,
      // A rate only means anything if it did not change during the month.
      dailyRate: new Set(runs.map(r => (r.items || [])
        .find(i => i.employeeId === employeeId)?.dailyRate)).size === 1
        ? Number(shape?.dailyRate || 0) : 0,
      salary: Number(shape?.salary || 0) || null,
      periodDays: Number(shape?.periodDays || 0) || null,
    },
    payments,
    runCount: runs.length,
  };
}

/**
 * Does this run need the operator to confirm they mean to pay overlapping days
 * a SECOND time?
 *
 * Overlapping dates alone are not the question. The run already nets prior
 * payment off each line -- Akbar's August shows 8,100 earned, 7,200 already
 * paid, 900 to pay -- so a monthly run after a month of weekly ones overlaps
 * every one of them while paying nobody twice. Blocking that behind a checkbox
 * reading "pay these dates again anyway" asked the owner to agree to something
 * he was not doing, to collect a remainder he was owed. It also made the button
 * look broken, because a disabled button that is not styled as disabled just
 * does not respond.
 *
 * The real question is whether any line would hand over money for days already
 * paid WITHOUT that payment being netted off. A line that was netted has
 * alreadyPaid > 0; a re-run of an identical period nets to zero and is stopped
 * by "nothing to pay" long before this.
 */
export function needsOverlapConfirmation(items = [], overlappingRuns = []) {
  if (!overlappingRuns || overlappingRuns.length === 0) return false;
  return (items || []).some(i =>
    Number(i?.netPay || 0) > 0 && !(Number(i?.alreadyPaid || 0) > 0));
}

/**
 * What this employee has already been paid FOR THE DAYS IN A GIVEN WINDOW.
 *
 * Not the same as what they were paid this month. A monthly run covers the
 * whole month, so the month's total happens to be the right figure there; a
 * custom or weekly run does not. Subtracting a month of payments from five
 * days of earnings wipes the payout out: Akbar earned 1,800 for 17-21 Aug, had
 * 7,200 subtracted for the month, and the run offered zero while the screen
 * beside it correctly said 900 was still due.
 *
 * A prior run that only PARTLY overlaps is pro-rated by the days shared with
 * the window. A run covering 1-8 Aug overlapping a 5-10 Aug window paid for
 * four of its eight days inside that window, so half of it counts.
 *
 * A day-rate line is only ever pay for days already worked, so an earlier run
 * stops counting at the day it was processed. Without that, a whole-month run
 * made mid-month was spread over the days still to come, and every single-day
 * run for the rest of the month offered a little less than the day's rate.
 */
const SHOP_DAY = new Intl.DateTimeFormat('en-CA', {
  timeZone: 'Asia/Kolkata', year: 'numeric', month: '2-digit', day: '2-digit',
});

/** The shop's calendar day a run was processed on, or null if unreadable. */
function processedDay(stamp) {
  if (!stamp) return null;
  const d = new Date(stamp);
  return Number.isNaN(d.getTime()) ? null : SHOP_DAY.format(d);
}

/**
 * What an earlier run's line SETTLED for its days: the pay that left in cash
 * plus the pay set against a staff advance.
 *
 * Since staff advances (20270199) the server stores `netPay` as the cash only
 * and keeps the whole figure as `earnedNet` (netPay + advanceRecovered). Netting
 * on cash alone meant a day whose pay all went to an advance (netPay 0) looked
 * unpaid and could be paid again, and a part-recovered day was netted short by
 * the recovered part. A line saved before advances has neither field and its
 * netPay is the whole figure.
 */
export function settledOf(item) {
  if (!item) return 0;
  const earned = item.earnedNet == null ? NaN : Number(item.earnedNet);
  if (Number.isFinite(earned)) return earned;
  return Number(item.netPay || 0) + Number(item.advanceRecovered || 0);
}

/**
 * The BASE pay an earlier run's line settled for its days.
 *
 * Bonus, overtime and commission are paid once, for the run they were added
 * to: they are not pay for days, so a later run over the same days must not
 * set them against its base pay. Deductions and statutory deductions were
 * charges taken from that pay, not pay left owing, so they do not make the
 * days "unpaid" either. What the line settled for its days is therefore its
 * base pay less the part an even earlier run had already covered.
 *
 * A line saved without basePay (very old) falls back to what it settled.
 */
export function baseSettledOf(item) {
  if (!item) return 0;
  const base = item.basePay == null ? NaN : Number(item.basePay);
  if (!Number.isFinite(base)) return settledOf(item);
  return Math.max(0, base - (Number(item.alreadyPaid) || 0));
}

/**
 * The part of a line's base pay that fell on the days lo..hi.
 *
 * A day-rate line made since this change records `dayPay`, its wage per worked
 * day; its share is exactly the wage of the overlapping days. Every other line
 * (salaried, or a day-rate line saved before `dayPay`) is spread evenly over
 * the calendar days it covered: right for salaries, which accrue by the day,
 * and the old rule for day-rate lines, which recorded only a count.
 */
function shareOfDays(item, pFrom, pTo, lo, hi, dayCount) {
  const dp = item?.dayPay;
  if (dp && typeof dp === 'object' && !Array.isArray(dp)) {
    let all = 0, inside = 0;
    for (const [day, v] of Object.entries(dp)) {
      const w = Number(v) || 0;
      if (w <= 0) continue;
      all += w;
      if (day >= lo && day <= hi) inside += w;
    }
    if (all > 0) return inside / all;
  }
  const runDays = dayCount(pFrom, pTo);
  const shared = dayCount(lo, hi);
  if (runDays <= 0 || shared <= 0) return 0;
  return shared >= runDays ? 1 : shared / runDays;
}

/**
 * What earlier runs already covered for the days in [from, to]: the base pay
 * (see baseSettledOf) and, per statutory line, what was already deducted.
 *
 * Statutory deductions (EPF, ESI, professional tax, TDS) are worked out on a
 * month's wage with monthly ceilings and slabs. A later run over days an
 * earlier run paid works them out again on the whole wage and charges only
 * what the earlier run did not, so neither the employee nor the statutory
 * register is charged twice. `statutory` maps a line's label to the amount
 * already deducted; a line saved with only a total (no statutoryLines) is
 * kept under '*'. Each earlier run counts by the same share as its base pay.
 */
export function coveredForWindow({ from, to, employeeId, records = [] } = {}) {
  const out = { base: 0, statutory: {} };
  if (!from || !to || !employeeId) return out;
  const wFrom = parseISO(from), wTo = parseISO(to);
  if (Number.isNaN(wFrom.getTime()) || Number.isNaN(wTo.getTime())) return out;

  const dayCount = (a, b) => Math.round((parseISO(b) - parseISO(a)) / 86400000) + 1;

  let base = 0;
  for (const r of records || []) {
    if (!r || r.deleted_at) continue;
    const p = parsePeriod(r.period);
    if (!p) continue;

    const item = (r.items || []).find(i => i.employeeId === employeeId);
    if (!item) continue;
    const net = baseSettledOf(item);

    // Day-rate pay covers nothing after the day the run was made. Only ever
    // shortens the period, and never to before it starts, so a run dated ahead
    // of its own processing still counts for the days it names.
    let pTo = p.to;
    if (['DAILY', 'HOURLY'].includes(String(item.payType || '').toUpperCase())) {
      const done = processedDay(r.processed_at);
      if (done && done >= p.from && done < pTo) pTo = done;
    }

    // Intersection of the prior run's period with this window.
    const lo = p.from > from ? p.from : from;
    const hi = pTo    < to   ? pTo    : to;
    if (lo > hi) continue;

    const share = shareOfDays(item, p.from, pTo, lo, hi, dayCount);
    if (!(share > 0)) continue;
    if (net > 0) base += net * share;

    // A line saved without basePay is counted above by what it settled, which
    // is already after its statutory: netting that statutory again would
    // count it twice.
    if (!(Number(item.basePay) > 0)) continue;
    const lines = Array.isArray(item.statutoryLines) ? item.statutoryLines : null;
    if (lines && lines.length) {
      for (const l of lines) {
        const amt = Number(l?.amount) || 0;
        if (amt > 0) out.statutory[l.label] = (out.statutory[l.label] || 0) + amt * share;
      }
    } else if (Number(item.statutoryTotal) > 0) {
      out.statutory['*'] = (out.statutory['*'] || 0) + Number(item.statutoryTotal) * share;
    }
  }
  out.base = Math.round(base);
  for (const k of Object.keys(out.statutory)) out.statutory[k] = Math.round(out.statutory[k]);
  return out;
}

/**
 * PROPOSAL (owner + CA, not decided): statutory is assessed per employee per
 * calendar month. For each calendar month the run [from, to] touches, the
 * month-to-date wage is what earlier live runs already paid in that month
 * plus what this run adds there (its base on those days less the part an
 * earlier run already paid), and `already` is what earlier runs deducted in
 * that month, by label. The caller charges, per month,
 * statutory(month-to-date wage) - already, never below 0.
 *
 * `run` is the line being worked out: { basePay, dayPay? }.
 */
export function statutoryMonths({ from, to, employeeId, records = [], run = {} } = {}) {
  if (!from || !to || !employeeId) return [];
  const f = parseISO(from), t = parseISO(to);
  if (Number.isNaN(f.getTime()) || Number.isNaN(t.getTime()) || from > to) return [];
  const dayCount = (a, b) => Math.round((parseISO(b) - parseISO(a)) / 86400000) + 1;
  const iso = (d) => d.toISOString().slice(0, 10);

  const out = [];
  // Year and month from the text: a Date at local midnight is the previous
  // day in UTC east of Greenwich (the shop's own zone, IST).
  let y = Number(from.slice(0, 4)), m = Number(from.slice(5, 7)) - 1;
  for (;;) {
    const mStart = iso(new Date(Date.UTC(y, m, 1)));
    if (mStart > to) break;
    const mEnd = iso(new Date(Date.UTC(y, m + 1, 0)));
    const lo = from > mStart ? from : mStart;
    const hi = to < mEnd ? to : mEnd;
    if (lo > hi) { m += 1; if (m > 11) { m = 0; y += 1; } continue; }
    const thisBase = (Number(run.basePay) || 0) * shareOfDays(run, from, to, lo, hi, dayCount);
    const inMonth = coveredForWindow({ from: mStart, to: mEnd, employeeId, records });
    const overlap = coveredForWindow({ from: lo, to: hi, employeeId, records }).base;
    out.push({
      month: mStart.slice(0, 7), from: lo, to: hi,
      wage: Math.max(0, Math.round(inMonth.base + thisBase - overlap)),
      already: inMonth.statutory,
    });
    m += 1;
    if (m > 11) { m = 0; y += 1; }
  }
  return out;
}

export function paidForWindow(args = {}) {
  return coveredForWindow(args).base;
}
