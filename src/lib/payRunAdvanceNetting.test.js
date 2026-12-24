import { describe, it, expect } from 'vitest';
import { payRunItem } from './payRun';
import { paidForWindow, settledOf, needsOverlapConfirmation } from './payrollPeriods';

// Since staff advances (20270199) process_payroll_run stores a line as
//   earnedNet        what the person earned for the run (after deductions)
//   advanceRecovered the part of it set against a staff advance
//   netPay           earnedNet - advanceRecovered: the cash handed over
// Netting earlier runs on netPay alone treats advance-settled pay as unpaid.
// "before" below is the old rule, reproduced by hiding the two advance
// fields from the earlier run (the old code read netPay only).

const daily = { id: 'd1', name: 'Day Worker', status: 'ACTIVE', pay_type: 'DAILY', daily_rate: 600 };
const monthly = { id: 'm1', name: 'Salaried', status: 'ACTIVE', pay_type: 'MONTHLY', salary: 18000 };

const days = (from, n, status = 'PRESENT') => {
  const out = {};
  const d = new Date(`${from}T00:00:00`);
  for (let i = 0; i < n; i += 1) {
    const x = new Date(d); x.setDate(d.getDate() + i);
    const iso = `${x.getFullYear()}-${String(x.getMonth() + 1).padStart(2, '0')}-${String(x.getDate()).padStart(2, '0')}`;
    out[iso] = { status };
  }
  return out;
};

const run = (id, period, processed_at, employeeId, { earned, recovered }) => ({
  id, period, processed_at,
  items: [{ employeeId, payType: employeeId === 'd1' ? 'DAILY' : 'MONTHLY',
    earnedNet: earned, advanceRecovered: recovered, netPay: earned - recovered }],
});
const oldShape = (r) => ({ ...r, items: r.items.map(({ earnedNet, advanceRecovered, ...rest }) => rest) });

const cost = (employee, att, from, to, records) =>
  payRunItem({ employee, days: att, from, to, records }).netPay;

const CASES = [
  {
    name: '1 day worker, 3 days fully taken into an advance, same 3 days costed again',
    employee: daily, att: days('2026-12-07', 3), from: '2026-12-07', to: '2026-12-09',
    prior: run('r1', '2026-12-07/2026-12-09', '2026-12-09T18:00:00Z', 'd1', { earned: 1800, recovered: 1800 }),
    before: 1800, after: 0,
  },
  {
    name: '2 day worker, 3 days part taken (500), then the whole week',
    employee: daily, att: days('2026-12-07', 5), from: '2026-12-07', to: '2026-12-11',
    prior: run('r2', '2026-12-07/2026-12-09', '2026-12-09T18:00:00Z', 'd1', { earned: 1800, recovered: 500 }),
    before: 1700, after: 1200,
  },
  {
    name: '3 salaried, 1-15 Nov paid with 2,000 taken, then the month',
    employee: monthly, att: {}, from: '2026-11-01', to: '2026-11-30',
    prior: run('r3', '2026-11-01/2026-11-15', '2026-11-15T18:00:00Z', 'm1', { earned: 9000, recovered: 2000 }),
    before: 11000, after: 9000,
  },
  {
    name: '4 salaried, 1-15 Nov fully taken into an advance, then the month',
    employee: monthly, att: {}, from: '2026-11-01', to: '2026-11-30',
    prior: run('r4', '2026-11-01/2026-11-15', '2026-11-15T18:00:00Z', 'm1', { earned: 9000, recovered: 9000 }),
    before: 18000, after: 9000,
  },
  {
    name: '5 day worker, 1-8 Dec fully taken, then 5-10 Dec (half the earlier run overlaps)',
    employee: daily, att: days('2026-12-01', 10), from: '2026-12-05', to: '2026-12-10',
    prior: run('r5', '2026-12-01/2026-12-08', '2026-12-08T18:00:00Z', 'd1', { earned: 4800, recovered: 4800 }),
    before: 3600, after: 1200,
  },
  {
    name: '6 no advance at all: nothing changes',
    employee: daily, att: days('2026-12-07', 5), from: '2026-12-07', to: '2026-12-11',
    prior: run('r6', '2026-12-07/2026-12-09', '2026-12-09T18:00:00Z', 'd1', { earned: 1800, recovered: 0 }),
    before: 1200, after: 1200,
  },
];

describe('netting earlier runs on what was settled, cash or advance', () => {
  for (const c of CASES) {
    it(c.name, () => {
      const before = cost(c.employee, c.att, c.from, c.to, [oldShape(c.prior)]);
      const after = cost(c.employee, c.att, c.from, c.to, [c.prior]);
      expect({ before, after }).toEqual({ before: c.before, after: c.after });
    });
  }

  it('a line saved before advances (netPay only) is netted as before', () => {
    const r = { id: 'old', period: '2026-12-07/2026-12-09', processed_at: '2026-12-09T18:00:00Z',
      items: [{ employeeId: 'd1', payType: 'DAILY', netPay: 1800 }] };
    expect(paidForWindow({ from: '2026-12-07', to: '2026-12-09', employeeId: 'd1', records: [r] })).toBe(1800);
  });

  it('settledOf: earnedNet first, else netPay + advanceRecovered, else netPay', () => {
    expect(settledOf({ earnedNet: 900, netPay: 0, advanceRecovered: 900 })).toBe(900);
    expect(settledOf({ netPay: 300, advanceRecovered: 600 })).toBe(900);
    expect(settledOf({ netPay: 900 })).toBe(900);
    expect(settledOf({ earnedNet: null, netPay: 900 })).toBe(900);
    expect(settledOf(null)).toBe(0);
  });

  it('a fully advance-settled run no longer asks to "pay these dates again"', () => {
    const c = CASES[0];
    const line = payRunItem({ employee: c.employee, days: c.att, from: c.from, to: c.to, records: [c.prior] });
    expect(needsOverlapConfirmation([line], [c.prior])).toBe(false);
    const old = payRunItem({ employee: c.employee, days: c.att, from: c.from, to: c.to, records: [oldShape(c.prior)] });
    expect(needsOverlapConfirmation([old], [c.prior])).toBe(true);
  });
});
