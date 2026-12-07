import { describe, it, expect, vi } from 'vitest';
import { readFileSync } from 'node:fs';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
import { clearLocalDataPlan, guardedClearLocalData, typedConfirmationOk } from './clearGuard';

const run = (summary, { typed, confirmAnswer = true } = {}) => {
  const clear = vi.fn(async () => {});
  const confirmEmpty = vi.fn(() => confirmAnswer);
  const readSummary = typeof summary === 'function' ? summary : async () => summary;
  return guardedClearLocalData({ readSummary, confirmEmpty, typed, clear }).then((r) => ({ ...r, clear, confirmEmpty }));
};

describe('Clear Local Data guard', () => {
  it('empty outbox: the plain confirm, then clear', async () => {
    const r = await run({ total: 0, failed: 0, bills: 0, failedBills: 0 });
    expect(r.confirmEmpty).toHaveBeenCalledTimes(1);
    expect(r.cleared).toBe(true);
    expect(r.clear).toHaveBeenCalledTimes(1);
  });

  it('unsent bills: says how many, and one OK is not enough', async () => {
    const summary = { total: 5, failed: 1, bills: 3, failedBills: 1 };
    const plan = clearLocalDataPlan(summary);
    expect(plan.kind).toBe('typed');
    expect(plan.message).toMatch(/^3 bills and 2 other changes on this computer have not been sent yet\. Clearing deletes them for good\./);
    expect(plan.message).toMatch(/1 of them has already been refused by the server/);
    expect(plan.message).toMatch(/type DELETE/);

    const r = await run(summary, { typed: '' });
    expect(r.cleared).toBe(false);
    expect(r.confirmEmpty).not.toHaveBeenCalled();
    expect(r.clear).not.toHaveBeenCalled();
    expect((await run(summary, { typed: 'delete' })).cleared).toBe(false);
  });

  it('one unsent bill: singular wording', () => {
    expect(clearLocalDataPlan({ total: 1, failed: 0, bills: 1, failedBills: 0 }).message)
      .toMatch(/^1 bill on this computer has not been sent yet\. Clearing deletes it for good\./);
  });

  it('typed DELETE clears', async () => {
    const r = await run({ total: 2, failed: 0, bills: 2, failedBills: 0 }, { typed: ' DELETE ' });
    expect(r.cleared).toBe(true);
    expect(r.clear).toHaveBeenCalledTimes(1);
    expect(typedConfirmationOk('DELETE')).toBe(true);
  });

  it('outbox unreadable: refuses, even with DELETE typed', async () => {
    vi.spyOn(console, 'error').mockImplementation(() => {});
    const r = await run(async () => { throw new Error('no db'); }, { typed: 'DELETE' });
    expect(r.cleared).toBe(false);
    expect(r.plan.kind).toBe('refuse');
    expect(r.plan.message).toMatch(/^Not cleared\./);
    expect(r.clear).not.toHaveBeenCalled();
  });

  it('the Electron menu item goes through the guarded listener, and nothing else wipes the outbox on that path', () => {
    const here = dirname(fileURLToPath(import.meta.url));
    const root = join(here, '..', '..', '..');
    const main = readFileSync(join(root, 'electron', 'main.cjs'), 'utf8');
    expect(main).toMatch(/Clear Local Data[^\n]*sendTroubleshoot\('reset-cache'\)/);
    const app = readFileSync(join(root, 'src', 'App.jsx'), 'utf8');
    const branch = app.slice(app.indexOf("action === 'reset-cache'"), app.indexOf("} catch (err) {\n        setToast({ msg: 'Troubleshoot action failed:"));
    expect(branch).toMatch(/clearLocalDataPlan/);
    expect(branch).not.toMatch(/clearOps\(\)/);
    // The only clearOps in App.jsx runs inside guardedClearLocalData's clear().
    expect(app.match(/clearOps\(\)/g)).toHaveLength(1);
    expect(app).toMatch(/guardedClearLocalData\(\{[\s\S]*clear: async \(\) => \{ await clearOps\(\); await clearAll\(\); \}/);
  });
});
