import { describe, it, expect } from 'vitest';
import { reminderLines, periodWords } from './gstr3bReminders';

const nov = { from: '2026-11-01', to: '2026-11-30' };

describe('GSTR-3B section 4 reminder lines (board 07)', () => {
  const lines = reminderLines({
    notRecorded: { bills: 14, value: 186420, billKeys: ['A', 'B'] },
    noGstin: { bills: 1, tax: 180, suppliers: [{ id: 'S9', name: 'Annapoorna Packaging', bills: 1, tax: 180 }] },
    noBillNo: { bills: 3, tax: 40, billKeys: ['C'] },
  }, nov);
  it('as drawn, in order', () => {
    expect(lines.map((l) => l.text)).toEqual([
      '14 purchases in November have no GST recorded, so no credit is counted for them.',
      '₹180.00 is not claimable: 1 bill from a supplier with no GSTIN saved (Annapoorna Packaging).',
      '3 bills have no supplier bill number',
    ]);
    expect(lines.map((l) => l.action)).toEqual(['See them ›', 'Add GSTIN ›', 'See them ›']);
  });
  it('each opens the bills or supplier behind it', () => {
    expect(lines[0]).toMatchObject({ to: '/purchases?gst=none&from=2026-11-01&to=2026-11-30', state: { billKeys: ['A', 'B'] } });
    expect(lines[1].to).toBe('/suppliers/ledger/S9');
    expect(lines[2]).toMatchObject({ to: '/purchases?gst=nobillno&from=2026-11-01&to=2026-11-30', state: { billKeys: ['C'] } });
  });
  it('nothing to remind: no lines; one bill reads singular', () => {
    expect(reminderLines({}, nov)).toEqual([]);
    expect(reminderLines({ noBillNo: { bills: 1 } }, nov)[0].text).toBe('1 bill has no supplier bill number');
  });
  it('period words', () => {
    expect(periodWords(nov)).toBe('in November');
    expect(periodWords({ from: '2026-11-01', to: '2026-11-15' })).toBe('in 1 Nov – 15 Nov 2026');
  });
});
