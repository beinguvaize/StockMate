import { describe, it, expect } from 'vitest';
import { reminderBills, periodLabel } from './gstReminderList';

const bills = [
  { id: 'A', date: '2026-11-18', bill_no: 'MWT/1', lines: [{ id: 'A1', bill_id: 'A' }, { id: 'A2', bill_id: 'A', tax_rate: 5 }] },
  { id: 'B', date: '2026-11-16', bill_no: '', lines: [{ id: 'B1', bill_id: 'B', tax_rate: 18 }] },
  { id: 'C', date: '2026-10-30', bill_no: 'X', lines: [{ id: 'C1' }] },
  { id: 'D', date: '2026-11-02', bill_no: 'Y', state: 'cancelled', lines: [{ id: 'D1' }] },
  { id: 'E', date: '2026-11-03', bill_no: 'Z', lines: [{ id: 'E1', cgst_amount: 4 }] },
];

describe('reminder list', () => {
  it('no GST: in the month, any line without GST, cancelled left out', () => {
    expect(reminderBills(bills, { mode: 'none', from: '2026-11-01', to: '2026-11-30' }).map((b) => b.id)).toEqual(['A']);
  });
  it('no bill number', () => {
    expect(reminderBills(bills, { mode: 'nobillno', from: '2026-11-01', to: '2026-11-30' }).map((b) => b.id)).toEqual(['B']);
  });
  it("the server's keys win over the local rule", () => {
    expect(reminderBills(bills, { mode: 'none', billKeys: ['C1', 'E'] }).map((b) => b.id)).toEqual(['C', 'E']);
  });
  it('period label', () => {
    expect(periodLabel('2026-11-01', '2026-11-30')).toBe('November 2026');
    expect(periodLabel('2026-11-01', '2026-11-15')).toBe('1 Nov – 15 Nov 2026');
    expect(periodLabel('2026-12-20', '2027-01-05')).toBe('20 Dec 2026 – 5 Jan 2027');
  });
});
