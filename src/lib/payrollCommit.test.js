import { describe, it, expect, vi } from 'vitest';
import { payRun, payOne, payFailureText, costFailureText, isRunOwnKeyCollision } from './payrollCommit';
import { readReply, cleanAdjustments } from './payRunClient';

vi.mock('./supabase', () => ({ supabase: { auth: { getSession: async () => ({ data: { session: null } }) } } }));

const answer = (items, { mustConfirm = false, period = '2026-11' } = {}) => ({
  period, mustConfirm, alreadyPaidRuns: [],
  run: { items, held: [], totalNet: items.reduce((t, i) => t + i.netPay, 0) },
});
const lines = [{ employeeId: 'a', netPay: 7000 }, { employeeId: 'b', netPay: 0 }];

describe('paying a run', () => {
  it('saves exactly the lines the server returned, with the run id and paid-by', async () => {
    const save = vi.fn(async () => ({ success: true }));
    const out = await payRun({ cost: async () => answer(lines), save, runId: 'run-1', method: 'BANK', shownTotal: 7000 });
    expect(out.status).toBe('saved');
    const [record, id] = save.mock.calls[0];
    expect(id).toBe('run-1');
    expect(record.paymentMethod).toBe('BANK');          // was always CASH for monthly runs
    expect(record.period).toBe('2026-11');
    expect(record.items).toEqual(lines);
  });

  it('stops when the figures moved since they were shown', async () => {
    const save = vi.fn();
    const out = await payRun({ cost: async () => answer(lines), save, runId: 'r', method: 'CASH', shownTotal: 6500 });
    expect(out.status).toBe('changed');
    expect(save).not.toHaveBeenCalled();
  });

  it('asks before paying dates that were already paid', async () => {
    const save = vi.fn(async () => ({ success: true }));
    const cost = async () => answer(lines, { mustConfirm: true });
    expect((await payRun({ cost, save, runId: 'r', method: 'CASH', shownTotal: 7000 })).status).toBe('confirm');
    expect(save).not.toHaveBeenCalled();
    expect((await payRun({ cost, save, runId: 'r', method: 'CASH', shownTotal: 7000, acknowledged: true })).status).toBe('saved');
  });

  it('saves nothing when nothing is owed', async () => {
    const save = vi.fn();
    expect((await payRun({ cost: async () => answer([{ employeeId: 'a', netPay: 0 }]), save })).status).toBe('nothing');
    expect(save).not.toHaveBeenCalled();
  });

  it('never claims a dropped connection did not save', async () => {
    const save = async () => ({ success: false, error: new TypeError('Failed to fetch') });
    const out = await payRun({ cost: async () => answer(lines), save, runId: 'r', method: 'CASH', shownTotal: 7000 });
    expect(out.status).toBe('failed');
    expect(out.failure.maySaved).toBe(true);
    expect(payFailureText(out.failure)).not.toMatch(/Not saved/);
    expect(payFailureText(out.failure)).toMatch(/may already be saved/);
  });

  it('gives the server’s own reason when it refused', async () => {
    const save = async () => ({ success: false, error: { message: 'Unknown way of paying: X' } });
    const out = await payRun({ cost: async () => answer(lines), save, runId: 'r', method: 'X', shownTotal: 7000 });
    expect(out.failure.maySaved).toBe(false);
    expect(payFailureText(out.failure)).toBe('Not saved. Unknown way of paying: X');
  });

  it('reports a failed costing without saving', async () => {
    const save = vi.fn();
    const out = await payRun({ cost: async () => { throw new Error('down'); }, save });
    expect(out.status).toBe('cost-failed');
    expect(save).not.toHaveBeenCalled();
  });
});

describe('paying one person', () => {
  it('switches them in and saves only their line', async () => {
    const save = vi.fn(async () => ({ success: true }));
    const cost = vi.fn(async (ids) => answer([{ employeeId: 'a', netPay: 7000 }, { employeeId: 'c', netPay: 9000 }]));
    const out = await payOne({ cost, save, runId: 'one-1', method: 'UPI', employeeId: 'c', shownAmount: 9000 });
    expect(cost).toHaveBeenCalledWith(['c']);
    expect(out.status).toBe('saved');
    expect(save.mock.calls[0][0].items).toEqual([{ employeeId: 'c', netPay: 9000 }]);
    expect(save.mock.calls[0][0].paymentMethod).toBe('UPI');
  });

  it('does nothing when they are owed nothing', async () => {
    const save = vi.fn();
    const out = await payOne({ cost: async () => answer([{ employeeId: 'a', netPay: 0 }]), save, employeeId: 'a' });
    expect(out.status).toBe('nothing');
    expect(save).not.toHaveBeenCalled();
  });
});

describe('the server reply', () => {
  const res = (status, body) => ({ ok: status < 400, status, json: async () => body });

  it('reads a costed run', async () => {
    const out = await readReply(res(200, { period: '2026-11', run: { items: [{ employeeId: 'a' }], totalNet: 5 }, already_paid_runs: [{ id: 'x' }], must_confirm_already_paid: true }));
    expect(out).toMatchObject({ period: '2026-11', mustConfirm: true, alreadyPaidRuns: [{ id: 'x' }] });
    expect(out.run.held).toEqual([]);
  });

  it('surfaces the server’s message', async () => {
    await expect(readReply(res(400, { reason: 'bad_dates', message: 'The end date is before the start date.' })))
      .rejects.toMatchObject({ kind: 'reason', reason: 'bad_dates', message: 'The end date is before the start date.' });
    await expect(readReply({ ok: false, status: 500, json: async () => { throw new Error('html'); } }))
      .rejects.toMatchObject({ message: 'The server answered 500.' });
  });

  it('sends only real adjustments', () => {
    expect(cleanAdjustments({ a: { bonus: '500', deductions: '', overtime: 0 }, b: { bonus: 'x' } })).toEqual({ a: { bonus: 500 } });
  });
});

describe('a server stall (gateway 504 / 502)', () => {
  const res = (status, body) => ({ ok: status < 400, status, json: async () => { if (body === undefined) throw new Error('not json'); return body; } });

  it('a save that got "upstream request timeout" may have saved: never "Not saved"', async () => {
    const save = vi.fn(async () => ({ success: false, error: { message: 'upstream request timeout', status: 504 } }));
    const out = await payRun({ cost: async () => answer(lines), save, runId: 'r', method: 'CASH', shownTotal: 7000 });
    expect(out.status).toBe('failed');
    expect(out.failure.maySaved).toBe(true);
    const text = payFailureText(out.failure);
    expect(text).not.toMatch(/Not saved/);
    expect(text).toMatch(/^This may already be saved: the server did not confirm it\. Press Confirm again: if it did go through, nobody is paid twice\./);
  });

  it('payroll-run 502 read_failed and a bare 504 are "could not reach", not a refusal', async () => {
    await expect(readReply(res(502, { error: 'read_failed', reason: 'read_failed', message: "Could not read the shop's payroll data: upstream request timeout" })))
      .rejects.toMatchObject({ kind: 'connection', message: "Couldn't reach the server. Nothing was changed. Try again." });
    await expect(readReply(res(504))).rejects.toMatchObject({ kind: 'connection' });
    await expect(readReply(res(403, { reason: 'forbidden', message: 'No.' }))).rejects.toMatchObject({ kind: 'reason', message: 'No.' });
  });

  it('a run that could not be costed says nothing was changed', async () => {
    const err = Object.assign(new Error("Couldn't reach the server. Nothing was changed. Try again."), { kind: 'connection' });
    const save = vi.fn();
    const out = await payRun({ cost: async () => { throw err; }, save, runId: 'r', method: 'CASH', shownTotal: 7000 });
    expect(out.status).toBe('cost-failed');
    expect(save).not.toHaveBeenCalled();
    expect(costFailureText(out.error)).toBe("Couldn't reach the server. Nothing was changed. Try again.");
    expect(costFailureText(new Error('Choose a start and an end date.'))).toBe('Nothing was paid: the pay figures could not be worked out. Choose a start and an end date.');
  });

  it('a press after a may-saved one that fails at costing keeps "may already be saved"', async () => {
    const err = Object.assign(new Error("Couldn't reach the server. Nothing was changed. Try again."), { kind: 'connection' });
    expect(costFailureText(err, { maySavedBefore: true, again: 'Press Confirm again' })).toBe(
      'The last press may already be saved: the server did not confirm it. This press could not reach the server, so it sent nothing. Press Confirm again: if it did go through, nobody is paid twice.');
    expect(costFailureText(new Error('Choose a start and an end date.'), { maySavedBefore: true, again: 'Press Pay again' })).toBe(
      'The last press may already be saved: the server did not confirm it. This press sent nothing: the pay figures could not be worked out (Choose a start and an end date.). Press Pay again: if it did go through, nobody is paid twice.');
  });

  it('the run id already taken (23505) and not read back says it is saved, never "Not saved. duplicate key"', async () => {
    const dup = { code: '23505', alreadySaved: true, message: 'duplicate key value violates unique constraint "payroll_pkey"' };
    const run = await payRun({ cost: async () => answer(lines), save: async () => ({ success: false, error: dup }), runId: 'r', method: 'CASH', shownTotal: 7000 });
    expect(run.failure.alreadySaved).toBe(true);
    expect(run.failure.maySaved).toBe(false);
    expect(payFailureText(run.failure)).toBe('This pay run is already saved: an earlier press went through, so nothing was paid twice. Close this and check the payroll history.');
    const one = await payOne({ cost: async () => answer(lines), save: async () => ({ success: false, error: { ...dup } }), runId: 'r', method: 'CASH', employeeId: lines[0].employeeId });
    expect(payFailureText(one.failure)).toMatch(/^This payment is already saved: /);
  });

  it('any other 23505 is the server refusing, not "already saved"', async () => {
    const other = { code: '23505', message: 'duplicate key value violates unique constraint "expenses_one_per_recurring_day"' };
    const run = await payRun({ cost: async () => answer(lines), save: async () => ({ success: false, error: other }), runId: 'r', method: 'CASH', shownTotal: 7000 });
    expect(run.failure.alreadySaved).toBeFalsy();
    expect(payFailureText(run.failure)).toMatch(/^Not saved\. /);
  });

  it("only the run's own key counts as its collision", () => {
    const dup = (c, key) => ({ code: '23505', message: `duplicate key value violates unique constraint "${c}"`, details: `Key (id)=(${key}) already exists.` });
    expect(isRunOwnKeyCollision(dup('payroll_pkey', 'r-1'), 'r-1')).toBe(true);
    // This run's own expense / advance key: its insert rolled back, nothing saved.
    expect(isRunOwnKeyCollision(dup('expenses_pkey', 'PAY-r-1-emp'), 'r-1')).toBe(false);
    expect(isRunOwnKeyCollision(dup('staff_advance_entries_pkey', 'ADVREC-r-1-adv'), 'r-1')).toBe(false);
    expect(isRunOwnKeyCollision(dup('payroll_pkey', 'r-1-x'), 'r-1')).toBe(false);
    expect(isRunOwnKeyCollision(dup('payroll_pkey', 'r-2'), 'r-1')).toBe(false);
    expect(isRunOwnKeyCollision(dup('expenses_pkey', 'PAY-r-10-emp'), 'r-1')).toBe(false);
    expect(isRunOwnKeyCollision(dup('expenses_one_per_recurring_day', 'r-1'), 'r-1')).toBe(false);
    expect(isRunOwnKeyCollision({ code: '23505', message: 'duplicate key' }, 'r-1')).toBe(false);
    expect(isRunOwnKeyCollision({ code: '42501', message: 'x' }, 'r-1')).toBe(false);
  });
});
