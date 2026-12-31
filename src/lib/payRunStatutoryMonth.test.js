import { describe, it, expect } from 'vitest';
import { payRunItem } from './payRun';
import { statutoryMonths } from './payrollPeriods';

// PROPOSAL (owner + CA, not decided): statutory assessed per employee per
// calendar month. Each run charges statutory on the month-to-date wage less
// what earlier live runs of that month already deducted, never below 0.

const range = (from, to) => { const o = {}; for (let d = new Date(`${from}T00:00:00Z`); d <= new Date(`${to}T00:00:00Z`); d.setUTCDate(d.getUTCDate() + 1)) o[d.toISOString().slice(0, 10)] = { status: 'PRESENT' }; return o; };
const sal = (x) => ({ id: 'm1', name: 'S', status: 'ACTIVE', pay_type: 'MONTHLY', salary: 18000, ...x });
const day = (x) => ({ id: 'd1', name: 'D', status: 'ACTIVE', pay_type: 'DAILY', daily_rate: 600, ...x });

function chain(emp, days, runs) {
  const recs = []; const out = [];
  runs.forEach(([from, to], i) => {
    const line = payRunItem({ employee: emp, days, from, to, records: recs });
    out.push(line);
    recs.push({ id: 'r' + i, period: `${from}/${to}`, processed_at: `${to}T18:00:00Z`, items: [{ ...line, earnedNet: line.netPay, advanceRecovered: 0 }] });
  });
  return out;
}
const halves = [['2026-11-01', '2026-11-15'], ['2026-11-16', '2026-11-30']];

const CASES = [
  // name, employee, days, runs, statutory per run, net per run
  ['H1 EPF halves: 1,080 + 720 = 1,800 (main 2,160)', sal({ epf_enabled: true }), {}, halves, [1080, 720], [7920, 8280]],
  ['H2 TDS 1,000/month halves: 1,000 + 0 (main 2,000)', sal({ tds_monthly: 1000 }), {}, halves, [1000, 0], [8000, 9000]],
  ['H3 PT Maharashtra halves: 175 + 25 = 200 (main 350)', sal({ professional_tax_state: 'MAHARASHTRA' }), {}, halves, [175, 25], [8825, 8975]],
  ['H4 ESI halves: 68 + 67 = 135 (main 136)', sal({ esi_enabled: true }), {}, halves, [68, 67], [8932, 8933]],
  ['P1 EPF 1-20 then 11-30: 1,440 + 360 = 1,800 (main 2,880, 409 2,160)', sal({ epf_enabled: true }), {},
    [['2026-11-01', '2026-11-20'], ['2026-11-11', '2026-11-30']], [1440, 360], [10560, 5640]],
  ['W1 EPF four weekly runs: 1,800 in all (main 2,160)', sal({ epf_enabled: true }), {},
    [['2026-11-01', '2026-11-07'], ['2026-11-08', '2026-11-14'], ['2026-11-15', '2026-11-21'], ['2026-11-22', '2026-11-30']],
    [504, 504, 504, 288], [3696, 3696, 3696, 5112]],
  ['W2 EPF day rate in thirds: 1,800 in all (main 2,160)', day({ epf_enabled: true }), range('2026-11-01', '2026-11-30'),
    [['2026-11-01', '2026-11-10'], ['2026-11-11', '2026-11-20'], ['2026-11-21', '2026-11-30']], [720, 720, 360], [5280, 5280, 5640]],
  ['M1 a whole month alone is the month figure, as on main', sal({ epf_enabled: true, tds_monthly: 1000, professional_tax_state: 'MAHARASHTRA' }), {},
    [['2026-11-01', '2026-11-30']], [3000], [15000]],
];

describe('PROPOSAL: statutory per calendar month', () => {
  for (const [name, emp, days, runs, stat, nets] of CASES) {
    it(name, () => {
      const lines = chain(emp, days, runs);
      expect({ stat: lines.map(l => l.statutoryTotal), nets: lines.map(l => l.netPay) }).toEqual({ stat, nets });
    });
  }

  it('a run across two months is assessed in each month it touches', () => {
    const m = statutoryMonths({ from: '2026-11-16', to: '2026-12-15', employeeId: 'm1', records: [], run: { basePay: 18000 } });
    expect(m.map(x => [x.month, x.from, x.to, x.wage])).toEqual([
      ['2026-11', '2026-11-16', '2026-11-30', 9000],
      ['2026-12', '2026-12-01', '2026-12-15', 9000],
    ]);
  });
});
