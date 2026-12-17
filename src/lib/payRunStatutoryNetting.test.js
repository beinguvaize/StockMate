import { describe, it, expect } from 'vitest';
import { payRunItem, netStatutory } from './payRun';
import { coveredForWindow } from './payrollPeriods';

// A later run over days an earlier run paid works statutory deductions out on
// the whole wage (EPF ceiling, PT slab and monthly TDS are monthly figures),
// then charges only what the earlier run did not. "before" is the v2 rule
// (base netting only, statutory charged again in full), reproduced by hiding
// the earlier run's statutory lines.

const range = (from, to, status = 'PRESENT') => {
  const out = {};
  for (let d = new Date(`${from}T00:00:00Z`); d <= new Date(`${to}T00:00:00Z`); d.setUTCDate(d.getUTCDate() + 1)) {
    out[d.toISOString().slice(0, 10)] = { status };
  }
  return out;
};

function savedRun(id, employee, days, from, to, processed) {
  const line = payRunItem({ employee, days, from, to, records: [] });
  return { id, period: `${from}/${to}`, processed_at: `${processed}T18:00:00Z`,
    items: [{ ...line, earnedNet: line.netPay, advanceRecovered: 0 }] };
}
const hideStatutory = (r) => ({ ...r, items: r.items.map(({ statutoryLines: _l, statutoryTotal: _t, ...rest }) => rest) });

const salaried = (extra) => ({ id: 'm1', name: 'Salaried', status: 'ACTIVE', pay_type: 'MONTHLY', salary: 18000, ...extra });
const daily = (extra) => ({ id: 'd1', name: 'Day Worker', status: 'ACTIVE', pay_type: 'DAILY', daily_rate: 600, ...extra });

const CASES = [
  {
    name: 'S1 EPF, salaried: 1-15 Nov, then the month',
    employee: salaried({ epf_enabled: true }), first: ['2026-11-01', '2026-11-15'], days: {}, later: ['2026-11-01', '2026-11-30'],
    before: 7200, after: 8280, register: { before: 2880, after: 1800 },
  },
  {
    name: 'S2 EPF, day rate: 7-9 Dec, then 7-11 Dec',
    employee: daily({ epf_enabled: true }), first: ['2026-12-07', '2026-12-09'], days: range('2026-12-07', '2026-12-11'),
    later: ['2026-12-07', '2026-12-11'],
    before: 840, after: 1056, register: { before: 576, after: 360 },
  },
  {
    name: 'S3 TDS 1,000 a month, salaried: 1-15 Nov, then the month',
    employee: salaried({ tds_monthly: 1000 }), first: ['2026-11-01', '2026-11-15'], days: {}, later: ['2026-11-01', '2026-11-30'],
    before: 8000, after: 9000, register: { before: 2000, after: 1000 },
  },
  {
    name: 'S4 PT Gujarat: half month under the slab, so the first run charged none: no change',
    employee: salaried({ professional_tax_state: 'GUJARAT' }), first: ['2026-11-01', '2026-11-15'], days: {}, later: ['2026-11-01', '2026-11-30'],
    before: 8800, after: 8800, register: { before: 200, after: 200 },
  },
  {
    name: 'S5 PT Maharashtra: 175 on the half month, the month slab is 200: 25 more',
    employee: salaried({ professional_tax_state: 'MAHARASHTRA' }), first: ['2026-11-01', '2026-11-15'], days: {}, later: ['2026-11-01', '2026-11-30'],
    before: 8800, after: 8975, register: { before: 375, after: 200 },
  },
];

describe('statutory deductions are charged once across overlapping runs', () => {
  for (const c of CASES) {
    it(c.name, () => {
      const prior = savedRun('p', c.employee, c.days, c.first[0], c.first[1], c.first[1]);
      const [from, to] = c.later;
      const before = payRunItem({ employee: c.employee, days: c.days, from, to, records: [hideStatutory(prior)] });
      const after = payRunItem({ employee: c.employee, days: c.days, from, to, records: [prior] });
      const reg = (line) => prior.items[0].statutoryTotal + line.statutoryTotal;
      expect({ before: before.netPay, after: after.netPay }).toEqual({ before: c.before, after: c.after });
      expect({ before: reg(before), after: reg(after) }).toEqual(c.register);
    });
  }

  it('the register per line adds up to one month: EPF 1,080 + 720 = 1,800', () => {
    const emp = salaried({ epf_enabled: true });
    const prior = savedRun('p', emp, {}, '2026-11-01', '2026-11-15', '2026-11-15');
    const line = payRunItem({ employee: emp, days: {}, from: '2026-11-01', to: '2026-11-30', records: [prior] });
    expect(prior.items[0].statutoryLines.map(l => [l.label, l.amount])).toEqual([['Provident fund', 1080]]);
    expect(line.statutoryLines.map(l => [l.label, l.amount])).toEqual([['Provident fund', 720]]);
  });

  it('an earlier total saved without lines is spread over the lines in proportion, total exact', () => {
    expect(netStatutory(
      [{ label: 'Provident fund', amount: 1800 }, { label: 'TDS', amount: 1000 }],
      { '*': 2080 },
    )).toEqual([{ label: 'Provident fund', amount: 463 }, { label: 'TDS', amount: 257 }]);
    expect(netStatutory([{ label: 'TDS', amount: 1000 }], { '*': 5000 })).toEqual([]);
  });

  it('earlier line with basePay and only a statutory total: month nets to 8,280, split by label', () => {
    const emp = salaried({ epf_enabled: true, tds_monthly: 1000 });
    const saved = savedRun('p', emp, {}, '2026-11-01', '2026-11-15', '2026-11-15');
    const { statutoryLines: _l, ...rest } = saved.items[0];
    const prior = { ...saved, items: [rest] };
    expect(rest.statutoryTotal).toBe(2080);
    const line = payRunItem({ employee: emp, days: {}, from: '2026-11-01', to: '2026-11-30', records: [prior] });
    expect(line.netPay).toBe(8280);
    expect(line.statutoryLines.map(l => [l.label, l.amount])).toEqual([['Provident fund', 463], ['TDS', 257]]);
    expect(rest.statutoryTotal + line.statutoryTotal).toBe(2800);
  });

  it('earlier line with NO basePay is not netted twice (Tester: 10,360 in v3, 8,280 on main)', () => {
    const emp = salaried({ epf_enabled: true, tds_monthly: 1000 });
    const prior = { id: 'old', period: '2026-11-01/2026-11-15', processed_at: '2026-11-15T18:00:00Z',
      items: [{ employeeId: 'm1', payType: 'MONTHLY', netPay: 6920, statutoryTotal: 2080 }] };
    const line = payRunItem({ employee: emp, days: {}, from: '2026-11-01', to: '2026-11-30', records: [prior] });
    expect(coveredForWindow({ from: '2026-11-01', to: '2026-11-30', employeeId: 'm1', records: [prior] }))
      .toEqual({ base: 6920, statutory: {} });
    expect([line.netPay, line.statutoryTotal]).toEqual([8280, 2800]);
  });

  it('a partly overlapping earlier run counts by its share of the days', () => {
    const emp = daily({ epf_enabled: true });
    const prior = savedRun('p', emp, range('2026-12-01', '2026-12-08'), '2026-12-01', '2026-12-08', '2026-12-08');
    // 8 days, EPF 576; 4 of the 8 worked days fall in 5-10 Dec.
    expect(coveredForWindow({ from: '2026-12-05', to: '2026-12-10', employeeId: 'd1', records: [prior] }))
      .toEqual({ base: 2400, statutory: { 'Provident fund': 288 } });
  });

  it('no statutory set up: nothing changes', () => {
    const emp = salaried();
    const prior = savedRun('p', emp, {}, '2026-11-01', '2026-11-15', '2026-11-15');
    const line = payRunItem({ employee: emp, days: {}, from: '2026-11-01', to: '2026-11-30', records: [prior] });
    expect([line.netPay, line.statutoryTotal, line.statutoryLines]).toEqual([9000, 0, []]);
  });
});
