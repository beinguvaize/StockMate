import React from 'react';
import { describe, it, expect, vi, beforeEach } from 'vitest';
import { renderToStaticMarkup } from 'react-dom/server';

/**
 * Pay one person: the answer it pays from is also handed to the Rust core's
 * check, which can neither hold the payment up nor change it.
 */
const seen = {};
vi.mock('../../lib/payRunClient', () => ({ fetchPayRun: async (q) => { seen.asked = q; if (seen.down) throw new Error('down'); return seen.data; } }));
vi.mock('../../lib/rustcore/payrollShadow', () => ({ shadowPayRun: (...a) => { seen.checks.push(a); return new Promise(() => {}); } }));
vi.mock('../ui/Dialog', () => ({ default: ({ children }) => <div>{children}</div> }));
vi.mock('../ui/button', () => ({ Button: ({ children, onClick }) => { seen.buttons.push([String(children), onClick]); return null; } }));

globalThis.React = React;
const { default: PayOneDialog } = await import('./PayOneDialog.jsx');

const employee = { id: 'a', name: 'Staff A' };
const line = { employeeId: 'a', netPay: 7000 };
const records = [{ id: 'r1' }];
const press = async () => {
  renderToStaticMarkup(<PayOneDialog open onClose={() => {}} tenantId="t1" employee={employee} month="2026-11" amount={7000}
    processPayroll={async (run) => { seen.saved = run; return { success: true }; }} employees={[employee]} records={records} />);
  await seen.buttons.find(([label]) => label.startsWith('Pay '))[1]();
};

describe('Pay one person and the check', () => {
  beforeEach(() => { Object.assign(seen, { checks: [], buttons: [], saved: null, down: false, data: { period: '2026-11', run: { from: '2026-11-01', to: '2026-11-30', items: [line], held: [] } } }); });

  it('hands over the answer it pays from, and pays without waiting for the check', async () => {
    await press();
    expect(seen.asked).toMatchObject({ from: '2026-11-01', to: '2026-11-30', includeOnLeave: ['a'] });
    expect(seen.checks).toEqual([['t1', seen.data.run, { employees: [employee], records }]]);
    expect(seen.saved.items).toEqual([line]);
  });

  it('no answer from the server: nothing is checked and nothing is saved', async () => {
    seen.down = true;
    await press();
    expect(seen.checks).toEqual([]);
    expect(seen.saved).toBe(null);
  });
});
