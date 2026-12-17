import { describe, it, expect, vi } from 'vitest';
import { payRun, payOne, payFailureText } from './payrollCommit';

vi.mock('./supabase', () => ({ supabase: { auth: { getSession: async () => ({ data: { session: null } }) } } }));

// 20270224: the save carries the ids of the runs its costing saw; the server
// refuses (PT409) only a run saved since. No list: no check (older server).
const answer = (items, { mustConfirm = false, seen = ['r-old'] } = {}) => ({
  period: '2026-11', mustConfirm, alreadyPaidRuns: [], seenRunIds: seen,
  run: { items, held: [], totalNet: items.reduce((t, i) => t + i.netPay, 0) },
});
const lines = [{ employeeId: 'a', netPay: 3000, alreadyPaid: 0 }];
const refusal = {
  code: 'PT409', status: 409,
  message: 'Akbar already has pay saved for some of these dates, in a run saved after these figures were worked out. Nothing was paid.',
  hint: 'The figures have been worked out again with that run counted. Check them, then pay what is still owed.',
};

describe('the runs the costing saw', () => {
  it('go with every save: the run dialog and pay-one', async () => {
    const save = vi.fn(async () => ({ success: true }));
    await payRun({ cost: async () => answer(lines, { mustConfirm: true }), save, runId: 'r', method: 'CASH', shownTotal: 3000, acknowledged: true });
    expect(save.mock.calls[0][0].seenRunIds).toEqual(['r-old']);
    expect(save.mock.calls[0][0]).not.toHaveProperty('acknowledgedRepeat');
    await payOne({ cost: async () => answer(lines, { seen: ['x', 'y'] }), save, runId: 'r', method: 'CASH', employeeId: 'a' });
    expect(save.mock.calls[1][0].seenRunIds).toEqual(['x', 'y']);
  });

  it('an older payroll-run sends no list: nothing is sent, the server does not check', async () => {
    const save = vi.fn(async () => ({ success: true }));
    await payRun({ cost: async () => answer(lines, { seen: null }), save, runId: 'r', method: 'CASH', shownTotal: 3000 });
    expect(save.mock.calls[0][0].seenRunIds).toBeNull();
  });

  it('a refused repeat says the server\'s sentence and hint, never "may already be saved"', async () => {
    const out = await payRun({ cost: async () => answer(lines), save: async () => ({ success: false, error: refusal }), runId: 'r', method: 'CASH', shownTotal: 3000 });
    expect(out.failure.repeat).toBe(true);
    expect(out.failure.maySaved).toBe(false);
    expect(payFailureText(out.failure)).toBe(`${refusal.message} ${refusal.hint}`);
  });

  it('pay-one refused as a repeat is costed again and returns the new amount', async () => {
    const cost = vi.fn()
      .mockResolvedValueOnce(answer([{ employeeId: 'a', netPay: 3000 }]))
      .mockResolvedValueOnce(answer([{ employeeId: 'a', netPay: 500 }], { seen: ['r-old', 'r-new'] }));
    const out = await payOne({ cost, save: async () => ({ success: false, error: refusal }), runId: 'r', method: 'CASH', employeeId: 'a' });
    expect(cost).toHaveBeenCalledTimes(2);
    expect(out.recosted).toBe(true);
    expect(out.line.netPay).toBe(500);
    expect(out.failure.repeat).toBe(true);
  });
});
