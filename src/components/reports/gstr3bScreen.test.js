import { describe, it, expect } from 'vitest';
import {
  wholeMonth, periodDates, stepperLabel, heroLabel, stepMonth, presetFor, periodMenuLabel,
  heroSum, sectionFigures, tableHtml, returnPrintHtml,
} from './gstr3bScreen';
import { buildGSTR3B, setoffFromServer, buildItcLedger } from '../../utils/gstReporting';

const nov = { from: '2026-11-01', to: '2026-11-30' };
const presets = [
  { id: 'THIS_MONTH', label: 'This Month', from: '2026-12-01', to: '2026-12-31' },
  { id: 'LAST_MONTH', label: 'Last Month', from: '2026-11-01', to: '2026-11-30' },
  { id: 'THIS_FY', label: 'This FY', from: '2026-04-01', to: '2027-03-31' },
];

describe('GSTR-3B page: period words', () => {
  it('a whole month reads as the month; anything else as its dates', () => {
    expect(wholeMonth(nov)).toEqual({ y: 2026, m: 11 });
    expect(wholeMonth({ from: '2026-11-01', to: '2026-11-29' })).toBeNull();
    expect(wholeMonth({ from: '2024-02-01', to: '2024-02-29' })).toEqual({ y: 2024, m: 2 });
    expect(periodDates(nov)).toBe('1 Nov – 30 Nov 2026');
    expect(periodDates({ from: '2026-04-01', to: '2027-03-31' })).toBe('1 Apr 2026 – 31 Mar 2027');
    expect(stepperLabel(nov)).toBe('November 2026');
    expect(heroLabel(nov)).toBe('Net tax to pay for November');
    expect(heroLabel({ from: '2026-04-01', to: '2027-03-31' })).toBe('Net tax to pay for 1 Apr 2026 – 31 Mar 2027');
  });

  it('the stepper moves a whole month, across years', () => {
    expect(stepMonth(nov, -1)).toEqual({ from: '2026-10-01', to: '2026-10-31' });
    expect(stepMonth({ from: '2026-12-01', to: '2026-12-31' }, 1)).toEqual({ from: '2027-01-01', to: '2027-01-31' });
    expect(stepMonth({ from: '2026-01-15', to: '2026-02-10' }, -1)).toEqual({ from: '2025-12-01', to: '2025-12-31' });
    expect(stepMonth({}, 1)).toBeNull();
  });

  it('a range that is a preset is that preset; the menu says Month for any month', () => {
    expect(presetFor(presets, nov)).toBe('LAST_MONTH');
    expect(presetFor(presets, { from: '2026-10-01', to: '2026-10-31' })).toBe('');
    expect(periodMenuLabel(presets, { from: '2026-10-01', to: '2026-10-31' })).toBe('Month');
    expect(periodMenuLabel(presets, { from: '2026-04-01', to: '2027-03-31' })).toBe('This FY');
    expect(periodMenuLabel(presets, { from: '2026-04-03', to: '2026-05-09' })).toBe('Custom dates');
  });
});

const setoffRaw = {
  liability: { igst: 420, cgst: 47.26, sgst: 47.25, cess: 0 },
  paid_via_itc: { igst: 85.49, cgst: 47.26, sgst: 47.25, cess: 0 },
  itc_used: { igst: 0, cgst: 90, sgst: 90, cess: 0 },
  cash: { igst: 334.51, cgst: 0, sgst: 0, cess: 0 }, cash_total: 334.51,
  leftover: { igst: 0, cgst: 0, sgst: 0, cess: 0 }, leftover_total: 0,
};

describe('GSTR-3B page: the sum is the server set-off', () => {
  it('tax − ITC = net, each from the server answer', () => {
    const s = heroSum(setoffFromServer(setoffRaw));
    expect(s).toEqual({ tax: 514.51, itc: 180, net: 334.51 });
    expect(Math.round((s.tax - s.itc) * 100)).toBe(Math.round(s.net * 100));
  });
  it('not loaded (or failed): no figures, never a local sum', () => {
    expect(heroSum(setoffFromServer(null))).toEqual({ tax: null, itc: null, net: null });
    expect(heroSum(undefined)).toEqual({ tax: null, itc: null, net: null });
  });
});

describe('GSTR-3B page: section row figures', () => {
  const outward = {
    section3_1: {
      a: { taxable: 1000, igst: 0, cgst: 90, sgst: 90 },
      c: { taxable: 200, igst: 0, cgst: 0, sgst: 0 },
    },
    section3_2: [{ place_of_supply: 'Karnataka', taxable: 500, igst: 90, bills: 1 }, { place_of_supply: 'Goa', taxable: 100, igst: 18, bills: 1 }],
    counts: {}, unknown: {}, saved_tax_no_rate: {},
  };
  const inward = { itc: { igst: 0, cgst: 50, sgst: 50, cess: 0 } };
  const so = { ...setoffRaw, cash_total: 80, leftover: { igst: 0, cgst: 0, sgst: 0, cess: 0 } };

  it('each figure is the total of the rows that section shows', () => {
    const g = buildGSTR3B(outward, inward, so);
    const f = sectionFigures({ gstr3b: g, setoff: g.setoff, itcLedgerRows: buildItcLedger(g),
      tieoutRows: [{ metric: 'Total Tax', variance: -2, status: 'REVIEW' }] });
    expect(f['3_1']).toMatchObject({ fig: 180, sub: 'tax on ₹1,200.00 taxable' });
    expect(f['3_2'].fig).toBe(g.section3_2.reduce((a, r) => a + r.igst, 0));
    expect(f['4']).toMatchObject({ fig: 100, good: true, sub: 'net credit available' });
    expect(f['6_1']).toMatchObject({ fig: 80, sub: 'paid in cash' });
    expect(f.setoff.fig).toBe(80);
    expect(f.tieout).toMatchObject({ fig: -2, bad: true, sub: 'variance on total tax · Review' });
  });

  it('3.2 with no rows says so; set-off figures wait for the server', () => {
    const g = buildGSTR3B({ ...outward, section3_2: [] }, inward, null);
    const f = sectionFigures({ gstr3b: g, setoff: g.setoff });
    expect(f['3_2']).toEqual({ fig: 0, sub: 'no rows' });
    expect(f['6_1'].fig).toBeNull();
    expect(f.ledger.fig).toBeNull();
    expect(f.setoff.fig).toBeNull();
    expect(f.tieout).toMatchObject({ fig: 0, sub: 'variance on total tax · Matched' });
  });
});

describe('GSTR-3B page: print', () => {
  const tab = {
    label: 'X', data: [{ head: 'A & <B>', v: 1234.5 }], totals: { v: 1234.5 },
    columns: [{ key: 'head', label: 'Head' }, { key: 'v', label: 'Value', type: 'currency', align: 'right' }, { key: '_x', label: 'hidden' }],
  };
  it('one section: head, rows and TOTAL, escaped, money to 2 places', () => {
    const h = tableHtml(tab);
    expect(h).toContain('<th align="right">Value</th>');
    expect(h).toContain('A &amp; &lt;B&gt;');
    expect(h).toContain('<td align="right">1,234.50</td>');
    expect(h).toContain('<tr class="total-row"><td>TOTAL</td>');
    expect(h).not.toContain('hidden');
  });
  it('the whole return: the sum, status, notes and every section in order', () => {
    const h = returnPrintHtml({
      label: 'Net tax to pay for November', sum: { tax: 100, itc: 40, net: 60 },
      status: [['Period', '1 Nov – 30 Nov 2026']], notes: ['Note one', ''],
      groups: [{ title: 'The return', sections: [{ title: 'S1', no: '3.1', tab, printNotes: ['After one'] }] },
        { title: 'How it adds up', sections: [{ title: 'S2', no: 'Sec 49', tab }] }],
      foot: 'Figures are estimates.',
    });
    expect(h).toContain('Net tax to pay for November: ₹60.00');
    expect(h).toContain('Tax on your sales ₹100.00 − Tax already paid on purchases (ITC) ₹40.00 = Net tax to pay ₹60.00');
    expect(h.indexOf('S1 · 3.1')).toBeLessThan(h.indexOf('S2 · Sec 49'));
    expect(h).toContain('After one');
    expect(h).toContain('Note one');
    expect(h).toContain('Figures are estimates.');
    expect(h.match(/total-row/g)).toHaveLength(2);
  });
});
