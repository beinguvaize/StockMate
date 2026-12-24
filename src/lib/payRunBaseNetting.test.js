import { describe, it, expect } from 'vitest';
import { payRunItem, dayPayOf } from './payRun';
import { paidForWindow, baseSettledOf, settledOf, parsePeriod } from './payrollPeriods';

// What a later run takes off for days an earlier run already paid.
//
// (a) Only the earlier line's BASE pay is set against the days. Bonus,
//     overtime and commission were paid once, for that run; deductions were
//     charges taken from that pay. Netting the whole settled figure took a
//     bonus off the next run's base pay, and gave a deduction back.
// (b) A day-rate line records `dayPay` (wage per worked day), so the overlap is
//     netted by the wage of the days actually worked in it, not an even share
//     of the calendar days. A line saved without it (every line before this
//     change) keeps the even share.
//
// "before" is the rule on the PR 409 branch (bf067630), reproduced below.

function before409({ from, to, employeeId, records }) {
  const iso = (s) => new Date(`${s}T00:00:00Z`);
  const dayCount = (a, b) => Math.round((iso(b) - iso(a)) / 86400000) + 1;
  let total = 0;
  for (const r of records) {
    const p = parsePeriod(r.period);
    const item = r.items.find(i => i.employeeId === employeeId);
    const net = settledOf(item);
    if (!(net > 0)) continue;
    let pTo = p.to;
    const done = r.processed_at.slice(0, 10);
    if (item.payType === 'DAILY' && done >= p.from && done < pTo) pTo = done;
    const lo = p.from > from ? p.from : from;
    const hi = pTo < to ? pTo : to;
    if (lo > hi) continue;
    const runDays = dayCount(p.from, pTo), shared = dayCount(lo, hi);
    total += shared >= runDays ? net : net * (shared / runDays);
  }
  return Math.round(total);
}

const daily = { id: 'd1', name: 'Day Worker', status: 'ACTIVE', pay_type: 'DAILY', daily_rate: 600 };
const monthly = { id: 'm1', name: 'Salaried', status: 'ACTIVE', pay_type: 'MONTHLY', salary: 18000 };

const range = (from, to, status = 'PRESENT') => {
  const out = {};
  for (let d = new Date(`${from}T00:00:00Z`); d <= new Date(`${to}T00:00:00Z`); d.setUTCDate(d.getUTCDate() + 1)) {
    out[d.toISOString().slice(0, 10)] = { status };
  }
  return out;
};

/**
 * An earlier run as process_payroll_run saves it: the line payRunItem made,
 * then earnedNet / advanceRecovered / netPay as the server writes them.
 */
function savedRun(id, employee, days, from, to, processed, adjust = {}, recovered = 0, { old = false } = {}) {
  const line = payRunItem({ employee, days, from, to, records: [], adjust });
  const earned = line.netPay;
  const item = { ...line, earnedNet: earned, advanceRecovered: recovered, netPay: earned - recovered };
  if (old) delete item.dayPay; // a line saved before this change
  return { id, period: `${from}/${to}`, processed_at: `${processed}T18:00:00Z`, items: [item] };
}

const cost = (employee, days, from, to, records) => payRunItem({ employee, days, from, to, records }).netPay;
const baseOnly = (employee, days, from, to) => payRunItem({ employee, days, from, to, records: [] }).netPay;

const CASES = [
  // The Tester's two counter-examples.
  {
    name: 'T1 bonus 500 paid with 7-9 Dec; 7-11 Dec run must not lose it from base',
    employee: daily, days: range('2026-12-07', '2026-12-11'), from: '2026-12-07', to: '2026-12-11',
    prior: savedRun('t1', daily, range('2026-12-07', '2026-12-09'), '2026-12-07', '2026-12-09', '2026-12-09', { bonus: 500 }),
    before: 700, after: 1200,
  },
  {
    name: 'T2 1-8 Dec run paid 1-4 only (5-8 marked later); 5-10 Dec run pays all six days',
    employee: daily, days: { ...range('2026-12-01', '2026-12-04'), ...range('2026-12-05', '2026-12-10') },
    from: '2026-12-05', to: '2026-12-10',
    prior: savedRun('t2', daily, range('2026-12-01', '2026-12-04'), '2026-12-01', '2026-12-08', '2026-12-08'),
    before: 2400, after: 3600,
  },
  {
    name: 'T2b mirror: 1-8 Dec run paid 5-8 only; 5-10 Dec run owes only 9-10',
    employee: daily, days: range('2026-12-05', '2026-12-10'), from: '2026-12-05', to: '2026-12-10',
    prior: savedRun('t2b', daily, range('2026-12-05', '2026-12-08'), '2026-12-01', '2026-12-08', '2026-12-08'),
    before: 2400, after: 1200,
  },
  {
    name: 'T2 old line (no dayPay): even share, as before',
    employee: daily, days: { ...range('2026-12-01', '2026-12-04'), ...range('2026-12-05', '2026-12-10') },
    from: '2026-12-05', to: '2026-12-10',
    prior: savedRun('t2o', daily, range('2026-12-01', '2026-12-04'), '2026-12-01', '2026-12-08', '2026-12-08', {}, 0, { old: true }),
    before: 2400, after: 2400,
  },
  // The six cases of PR 409 (advance-settled pay): unchanged.
  {
    name: '409-1 3 days fully into an advance, same 3 days again',
    employee: daily, days: range('2026-12-07', '2026-12-09'), from: '2026-12-07', to: '2026-12-09',
    prior: savedRun('a1', daily, range('2026-12-07', '2026-12-09'), '2026-12-07', '2026-12-09', '2026-12-09', {}, 1800),
    before: 0, after: 0,
  },
  {
    name: '409-2 3 days, 500 into an advance, then the week',
    employee: daily, days: range('2026-12-07', '2026-12-11'), from: '2026-12-07', to: '2026-12-11',
    prior: savedRun('a2', daily, range('2026-12-07', '2026-12-09'), '2026-12-07', '2026-12-09', '2026-12-09', {}, 500),
    before: 1200, after: 1200,
  },
  {
    name: '409-3 salaried 1-15 Nov with 2,000 into an advance, then the month',
    employee: monthly, days: {}, from: '2026-11-01', to: '2026-11-30',
    prior: savedRun('a3', monthly, {}, '2026-11-01', '2026-11-15', '2026-11-15', {}, 2000),
    before: 9000, after: 9000,
  },
  {
    name: '409-4 salaried 1-15 Nov fully into an advance, then the month',
    employee: monthly, days: {}, from: '2026-11-01', to: '2026-11-30',
    prior: savedRun('a4', monthly, {}, '2026-11-01', '2026-11-15', '2026-11-15', {}, 9000),
    before: 9000, after: 9000,
  },
  {
    name: '409-5 1-8 Dec fully taken, then 5-10 Dec (every day worked)',
    employee: daily, days: range('2026-12-01', '2026-12-10'), from: '2026-12-05', to: '2026-12-10',
    prior: savedRun('a5', daily, range('2026-12-01', '2026-12-08'), '2026-12-01', '2026-12-08', '2026-12-08', {}, 4800),
    before: 1200, after: 1200,
  },
  {
    name: '409-6 no advance at all',
    employee: daily, days: range('2026-12-07', '2026-12-11'), from: '2026-12-07', to: '2026-12-11',
    prior: savedRun('a6', daily, range('2026-12-07', '2026-12-09'), '2026-12-07', '2026-12-09', '2026-12-09'),
    before: 1200, after: 1200,
  },
  // Cash-paid equivalents of the changed cases, and deductions.
  {
    name: 'C1 T1 with the bonus run taken fully into an advance',
    employee: daily, days: range('2026-12-07', '2026-12-11'), from: '2026-12-07', to: '2026-12-11',
    prior: savedRun('c1', daily, range('2026-12-07', '2026-12-09'), '2026-12-07', '2026-12-09', '2026-12-09', { bonus: 500 }, 2300),
    before: 700, after: 1200,
  },
  {
    name: 'C2 overtime 400 + commission 200 paid with 7-9 Dec, cash',
    employee: daily, days: range('2026-12-07', '2026-12-11'), from: '2026-12-07', to: '2026-12-11',
    prior: savedRun('c2', daily, range('2026-12-07', '2026-12-09'), '2026-12-07', '2026-12-09', '2026-12-09', { overtime: 400, commission: 200 }),
    before: 600, after: 1200,
  },
  {
    name: 'C3 salaried, bonus 1,000 with 1-15 Nov, then the month, cash',
    employee: monthly, days: {}, from: '2026-11-01', to: '2026-11-30',
    prior: savedRun('c3', monthly, {}, '2026-11-01', '2026-11-15', '2026-11-15', { bonus: 1000 }),
    before: 8000, after: 9000,
  },
  {
    name: 'D1 deduction 300 taken from 7-9 Dec, cash: the next run does not give it back',
    employee: daily, days: range('2026-12-07', '2026-12-11'), from: '2026-12-07', to: '2026-12-11',
    prior: savedRun('d1', daily, range('2026-12-07', '2026-12-09'), '2026-12-07', '2026-12-09', '2026-12-09', { deductions: 300 }),
    before: 1500, after: 1200,
  },
  {
    name: 'D2 salaried, deduction 500 from 1-15 Nov, then the month',
    employee: monthly, days: {}, from: '2026-11-01', to: '2026-11-30',
    prior: savedRun('d2', monthly, {}, '2026-11-01', '2026-11-15', '2026-11-15', { deductions: 500 }),
    before: 9500, after: 9000,
  },
];

describe('later runs net only the base pay of the days already paid', () => {
  for (const c of CASES) {
    it(c.name, () => {
      const base = baseOnly(c.employee, c.days, c.from, c.to);
      const before = Math.max(0, base - before409({ from: c.from, to: c.to, employeeId: c.employee.id, records: [c.prior] }));
      const after = cost(c.employee, c.days, c.from, c.to, [c.prior]);
      expect({ before, after }).toEqual({ before: c.before, after: c.after });
    });
  }

  it('the bonus is paid once: bonus run, then a same-days run, pays base + bonus in total', () => {
    const c = CASES[0];
    const first = c.prior.items[0];
    expect(first.netPay + cost(c.employee, c.days, c.from, c.to, [c.prior])).toBe(3000 + 500);
  });

  it('a chain of runs never pays a day twice (1-3, then 1-5 netted, then 1-7)', () => {
    const r1 = savedRun('k1', daily, range('2026-12-01', '2026-12-03'), '2026-12-01', '2026-12-03', '2026-12-03', { bonus: 200 });
    const l2 = payRunItem({ employee: daily, days: range('2026-12-01', '2026-12-05'), from: '2026-12-01', to: '2026-12-05', records: [r1] });
    const r2 = { id: 'k2', period: '2026-12-01/2026-12-05', processed_at: '2026-12-05T18:00:00Z',
      items: [{ ...l2, earnedNet: l2.netPay, advanceRecovered: 0 }] };
    const l3 = payRunItem({ employee: daily, days: range('2026-12-01', '2026-12-07'), from: '2026-12-01', to: '2026-12-07', records: [r1, r2] });
    expect([r1.items[0].netPay, l2.netPay, l3.netPay]).toEqual([2000, 1200, 1200]);
    expect(r1.items[0].netPay + l2.netPay + l3.netPay).toBe(7 * 600 + 200);
  });

  it('baseSettledOf: base less what an earlier run covered; old lines fall back to settled', () => {
    expect(baseSettledOf({ basePay: 1800, bonus: 500, earnedNet: 2300 })).toBe(1800);
    expect(baseSettledOf({ basePay: 3000, alreadyPaid: 1800, netPay: 1200 })).toBe(1200);
    expect(baseSettledOf({ basePay: 1000, alreadyPaid: 1500 })).toBe(0);
    expect(baseSettledOf({ netPay: 900 })).toBe(900);
    expect(baseSettledOf(null)).toBe(0);
  });

  it('dayPay: the wage of each worked day, half days at half, custom rates kept', () => {
    const days = { '2026-12-01': { status: 'PRESENT' }, '2026-12-02': { status: 'HALF_DAY' },
      '2026-12-03': { status: 'ABSENT' }, '2026-12-04': { status: 'PRESENT', custom_rate: 800 },
      '2026-12-09': { status: 'PRESENT' } };
    expect(dayPayOf(days, 600, '2026-12-01', '2026-12-08'))
      .toEqual({ '2026-12-01': 600, '2026-12-02': 300, '2026-12-04': 800 });
    const line = payRunItem({ employee: daily, days, from: '2026-12-01', to: '2026-12-08' });
    expect(line.dayPay).toEqual({ '2026-12-01': 600, '2026-12-02': 300, '2026-12-04': 800 });
    expect(payRunItem({ employee: monthly, days: {}, from: '2026-11-01', to: '2026-11-30' })).not.toHaveProperty('dayPay');
  });

  it('a dayPay of no worked days falls back to the even share', () => {
    const r = { id: 'z', period: '2026-12-01/2026-12-08', processed_at: '2026-12-08T18:00:00Z',
      items: [{ employeeId: 'd1', payType: 'DAILY', basePay: 800, dayPay: {} }] };
    expect(paidForWindow({ from: '2026-12-05', to: '2026-12-10', employeeId: 'd1', records: [r] })).toBe(400);
  });
});
