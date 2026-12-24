// A shop whose plan no longer includes Payroll keeps its past pay runs to
// read (Director, 17 Dec): no run, no add, no re-run, no delete.
import React from 'react';
import { describe, it, expect, vi } from 'vitest';
import { renderToStaticMarkup } from 'react-dom/server';
import { MemoryRouter } from 'react-router-dom';

const state = { records: [], allowed: false, perm: true };
vi.mock('../../lib/supabase', () => ({ supabase: { from: () => ({}), rpc: async () => ({ data: [] }), channel: () => ({ on: () => ({ subscribe: () => ({}) }) }), removeChannel() {} } }));
vi.mock('../../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: 't1', businessProfile: { name: 'Sample Shop' }, currentTenant: {},
  isModuleAllowed: (m) => (m === 'payroll' ? state.allowed : true), isModuleOn: () => true, businessType: 'RETAIL', loading: false }) }));
vi.mock('../../context/AuthContext', () => ({ useAuth: () => ({ session: {}, currentUser: { id: 'u', roles: ['OWNER'] }, hasPermission: () => state.perm, isOwner: true, loading: false }) }));
vi.mock('../../hooks/usePayroll', () => ({ usePayroll: () => ({ employees: [], payrollRecords: state.records, payrollPaymentMethods: {}, recordsError: null, recordsLoading: false, refetch() {} }) }));
vi.mock('../../hooks/useAccounts', () => ({ useAccounts: () => ({ accounts: [] }), accountForMethod: () => null }));
vi.mock('../../hooks/useNeedsInternet', () => ({ useOnline: () => true }));
vi.mock('../../pages/Payroll', () => ({ default: () => <div>FULL PAYROLL</div> }));
globalThis.React = React;

const { default: PayHistory } = await import('./PayHistory');
const { ProtectedRoute } = await import('../ProtectedRoute');
const { payrollHistoryPath } = await import('../../lib/payrollHistory');

const RUN = { id: 'R1', period: '2026-11-01_2026-11-30', processed_at: '2026-12-01T10:00:00Z', totalNet: 1000,
  items: [{ employeeId: 'E1', employeeName: 'Asha', netPay: 1000, baseSalary: 1000 }] };

describe('read-only pay history', () => {
  it('lists runs; no Run payroll, Add employee, Re-run or Delete', () => {
    const out = renderToStaticMarkup(<PayHistory readOnly records={[RUN]} />);
    expect(out).toContain('Pay runs');
    for (const w of ['Run payroll', 'Add employee', 'Re-run', 'Delete run']) expect(out).not.toContain(w);
  });
  it('empty: says so, no Run payroll', () => {
    const out = renderToStaticMarkup(<PayHistory readOnly records={[]} />);
    expect(out).toContain('no past pay runs');
    expect(out).not.toContain('Run payroll');
  });
  it('the normal history keeps its actions', () => {
    const out = renderToStaticMarkup(<PayHistory records={[RUN]} />);
    expect(out).toContain('Run payroll');
    expect(out).toContain('Add employee');
  });
});

describe('/payroll when the plan has no Payroll', () => {
  const at = (url) => renderToStaticMarkup(<MemoryRouter initialEntries={[url]}><ProtectedRoute><div>FULL PAYROLL</div></ProtectedRoute></MemoryRouter>);
  it('shows the history-only page, not the full page', () => {
    state.allowed = false; state.perm = true; state.records = [RUN];
    const out = at('/payroll');
    expect(out).toContain('pay-history-only');
    expect(out).toContain('Payroll is on the Pro plan');
    expect(out).not.toContain('FULL PAYROLL');
  });
  it('an employee sub-page keeps the upgrade screen', () => {
    state.allowed = false;
    const out = at('/payroll/employee/E1');
    expect(out).not.toContain('pay-history-only');
    expect(out).toContain('Upgrade Required');
  });
  it('a login without payroll view gets no history', () => {
    state.allowed = false; state.perm = false;
    expect(at('/payroll')).not.toContain('pay-history-only');
  });
  it('a plan with Payroll gets the full page', () => {
    state.allowed = true; state.perm = true;
    expect(at('/payroll')).toContain('FULL PAYROLL');
  });
  it('payrollHistoryPath', () => {
    expect(payrollHistoryPath('/payroll')).toBe(true);
    expect(payrollHistoryPath('/payroll/')).toBe(true);
    expect(payrollHistoryPath('/payroll/employee/1')).toBe(false);
    expect(payrollHistoryPath('/shop/payroll', 'shop')).toBe(true);
  });
});
