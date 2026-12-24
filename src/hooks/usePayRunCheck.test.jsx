import React from 'react';
import { describe, it, expect, vi, beforeEach } from 'vitest';
import { renderToStaticMarkup } from 'react-dom/server';
import { MemoryRouter } from 'react-router-dom';

/**
 * Both payroll screens hand the server's answer to the Rust core's check, and
 * only that. Effects do not run in a server render, so this file runs them.
 */
const seen = { calls: [], deps: [], previews: 0 };
const preview = (run) => ({ data: run && { run, alreadyPaidRuns: [], mustConfirm: false }, loading: false, error: null, reload() {}, retry() {} });
const state = {};
// Only the check's own effect is run: it is the one that calls shadowPayRun.
vi.mock('react', async (original) => {
  const real = await original();
  return { ...real, useEffect: (fn, deps) => { if (String(fn).includes('shadowPayRun')) { seen.deps.push(deps); fn(); } } };
});
vi.mock('../lib/rustcore/payrollShadow', () => ({ shadowPayRun: (...a) => { seen.calls.push(a); } }));
vi.mock('../lib/supabase', () => ({ supabase: {} }));
vi.mock('../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: 't1', businessProfile: {} }) }));
vi.mock('../context/NotificationContext', () => ({ useNotifications: () => ({ addNotification: () => {} }) }));
vi.mock('../context/OfflineContext', () => ({ useOffline: () => ({ online: true }) }));
vi.mock('./usePayroll', () => ({ usePayroll: () => state.payroll }));
vi.mock('./usePeople', () => ({ usePeople: () => ({ users: [] }) }));
vi.mock('./useAccounts', () => ({ useAccounts: () => ({ accounts: [] }), accountForMethod: () => '' }));
// The page asks first, then the Run payroll window.
vi.mock('./usePayRunPreview', () => ({ usePayRunPreview: () => preview([state.monthRun, state.windowRun][seen.previews++]) }));
vi.mock('./usePayrollAttendance', () => ({
  usePayrollAttendance: () => ({ attendance: {}, pending: {}, pendingCount: 0, problem: null, saving: false, loading: false, applyNote: null, reload() {}, save() {}, discard() {} }),
}));

globalThis.React = React;
const { usePayRunCheck } = await import('./usePayRunCheck');
const { default: Payroll } = await import('../pages/Payroll.jsx');

const runOf = (net) => ({ from: '2026-11-01', to: '2026-11-30', items: [], held: [], totalNet: net, totalBase: net });
const staff = [{ id: 'a', name: 'Staff A', status: 'ACTIVE', pay_type: 'MONTHLY', salary: 15000 }];
const saved = [{ id: 'r1', period: '2026-10', items: [] }];
const payroll = (over = {}) => ({
  employees: staff, payrollRecords: saved, payrollPaymentMethods: {}, loading: false, error: null, refetch() {},
  addEmployee() {}, updateEmployee() {}, deleteEmployee() {}, processPayroll() {}, deletePayrollRecord() {},
  loadAttendance() {}, saveAttendanceBatch() {}, ...over,
});

const render = (el) => renderToStaticMarkup(<MemoryRouter>{el}</MemoryRouter>);

describe('the check on a pay run', () => {
  beforeEach(() => {
    Object.assign(seen, { calls: [], deps: [], previews: 0 });
    Object.assign(state, { payroll: payroll(), monthRun: runOf(100), windowRun: runOf(200) });
  });

  it('is asked once for each answer, and never without one', () => {
    const One = ({ run }) => { usePayRunCheck('t1', run, { employees: staff, records: saved }); return null; };
    render(<One run={state.monthRun} />);
    expect(seen.calls).toEqual([['t1', state.monthRun, { employees: staff, records: saved }]]);
    expect(seen.deps).toEqual([[state.monthRun]]); // a new list alone asks nothing
    render(<One run={null} />);
    expect(seen.calls).toHaveLength(1);
  });

  it("the page's month and the Run payroll window are both checked, each on its own answer", () => {
    render(<Payroll />);
    expect(seen.calls).toEqual([
      ['t1', state.monthRun, { employees: staff, records: saved }],
      ['t1', state.windowRun, { employees: staff, records: saved }],
    ]);
  });

  it('pay runs that could not be read are passed as not known, never as none', () => {
    state.payroll = payroll({ payrollRecords: [], recordsError: new Error('down') });
    render(<Payroll />);
    expect(seen.calls.map((c) => c[2].records)).toEqual([null, null]);
  });
});
