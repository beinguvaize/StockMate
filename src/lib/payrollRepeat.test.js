import { describe, it, expect, vi } from 'vitest';
import { payRun, payOne, payFailureText } from './payrollCommit';

vi.mock('./supabase', () => ({ supabase: { auth: { getSession: async () => ({ data: { session: null } }) } } }));

// 20270224: the server checks the "already paid" rule again and refuses a
// repeat (PT409) unless the person confirmed it.
const answer = (items, { mustConfirm = false } = {}) => ({
  period: '2026-11', mustConfirm, alreadyPaidRuns: [],
  run: { items, held: [], totalNet: items.reduce((t, i) => t + i.netPay, 0) },
});
const lines = [{ employeeId: 'a', netPay: 3000, alreadyPaid: 0 }];
const refusal = {
  code: 'PT409', status: 409,
  message: 'Akbar already has pay saved for some of these dates, in a run saved after these figures were worked out. Nothing was paid.',
  hint: 'Open the pay run again to see what is still owed. To pay these dates again anyway, confirm the repeat and press again.',
};

describe('the repeat flag', () => {
  it('is sent only when the run asked and the person ticked the box', async () => {
    const save = vi.fn(async () => ({ success: true }));
    await payRun({ cost: async () => answer(lines, { mustConfirm: true }), save, runId: 'r', method: 'CASH', shownTotal: 3000, acknowledged: true });
    expect(save.mock.calls[0][0].acknowledgedRepeat).toBe(true);
    await payRun({ cost: async () => answer(lines), save, runId: 'r', method: 'CASH', shownTotal: 3000, acknowledged: true });
    expect(save.mock.calls[1][0].acknowledgedRepeat).toBe(false);
    await payOne({ cost: async () => answer(lines), save, runId: 'r', method: 'CASH', employeeId: 'a' });
    expect(save.mock.calls[2][0].acknowledgedRepeat).toBeUndefined();
  });

  it('a refused repeat says the server\'s sentence and hint, never "may already be saved"', async () => {
    const out = await payRun({ cost: async () => answer(lines), save: async () => ({ success: false, error: refusal }), runId: 'r', method: 'CASH', shownTotal: 3000 });
    expect(out.failure.repeat).toBe(true);
    expect(out.failure.maySaved).toBe(false);
    expect(payFailureText(out.failure)).toBe(`${refusal.message} ${refusal.hint}`);
  });
});
