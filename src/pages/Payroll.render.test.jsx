import React from 'react';
import { describe, it, expect, vi, beforeEach } from 'vitest';
import { renderToStaticMarkup } from 'react-dom/server';
import { MemoryRouter, Routes, Route } from 'react-router-dom';
import { buildPayRun } from '../lib/payRun';

/**
 * Smoke test: Payroll and the employee profile render their states with every
 * data hook stubbed. The figures are tested in lib/payrollView and
 * lib/payrollCommit; this catches a broken page before a shopkeeper does.
 */
const state = {};
vi.mock('../lib/supabase', () => ({ supabase: { from: () => ({ select: () => ({ eq: () => ({ eq: () => ({ is: () => ({ gte: () => ({ lte: () => ({ limit: async () => ({ data: [], error: null }) }) }) }) }) }) }) }), auth: { getSession: async () => ({ data: {} }) } } }));
vi.mock('../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: 't1', businessProfile: { businessName: 'Test shop' } }) }));
vi.mock('../context/NotificationContext', () => ({ useNotifications: () => ({ addNotification: () => {} }) }));
vi.mock('../hooks/usePayroll', () => ({ usePayroll: () => state.payroll }));
vi.mock('../hooks/usePeople', () => ({ usePeople: () => ({ users: [] }) }));
vi.mock('../hooks/useAccounts', () => ({ useAccounts: () => ({ accounts: [] }), accountForMethod: () => '' }));
vi.mock('../hooks/usePayRunPreview', () => ({ usePayRunPreview: () => state.preview }));
vi.mock('../context/OfflineContext', () => ({ useOffline: () => ({ online: state.online !== false }) }));
vi.mock('../hooks/usePayrollAttendance', () => ({
  usePayrollAttendance: () => ({ attendance: {}, pending: {}, pendingCount: 0, problem: null, saving: false, loading: false, applyNote: null, reload() {}, save() {}, discard() {} }),
}));

globalThis.React = React;
const { default: Payroll } = await import('./Payroll.jsx');
const { default: EmployeeProfile } = await import('./payroll/EmployeeProfile.jsx');

const staff = [
  { id: 'a', name: 'Staff A', status: 'ACTIVE', pay_type: 'MONTHLY', salary: 15000, department: 'Sales', position: 'Cashier', pan: 'ABCDE1821L' },
  { id: 'b', name: 'Staff B', status: 'INACTIVE', pay_type: 'DAILY', daily_rate: 600 },
];
const run = buildPayRun({ employees: staff, attendance: {}, records: [], from: '2026-11-01', to: '2026-11-30' });
const payroll = (over = {}) => ({
  employees: staff, payrollRecords: [], payrollPaymentMethods: {}, loading: false, error: null, refetch() {},
  addEmployee() {}, updateEmployee() {}, deleteEmployee() {}, processPayroll() {}, deletePayrollRecord() {},
  loadAttendance() {}, saveAttendanceBatch() {}, ...over,
});
const { offlineError, timeoutError } = await import('../lib/needsInternet');
const plain = (h) => h.replace(/<[^>]+>/g, ' ').replace(/&#x27;/g, "'").replace(/\s+/g, ' ');
const html = (path, el, route = '/payroll') => renderToStaticMarkup(
  <MemoryRouter initialEntries={[path]}><Routes><Route path={route} element={el} /></Routes></MemoryRouter>);

describe('Payroll page', () => {
  beforeEach(() => { state.online = true; state.payroll = payroll(); state.preview = { data: { period: '2026-11', run, alreadyPaidRuns: [], mustConfirm: false }, loading: false, error: null, reload() {} }; });

  it('shows the staff list with server figures, and inactive staff as not paid', () => {
    const out = html('/payroll?from=2026-11-01&to=2026-11-30', <Payroll />);
    expect(out).toContain('Staff A');
    expect(out).toContain('Inactive, not paid');
    expect(out).toContain('₹15,000');
  });

  it('says so when the figures could not be loaded, without zeros', () => {
    state.preview = { data: null, loading: false, error: new Error('down'), reload() {} };
    const out = html('/payroll', <Payroll />);
    expect(out).toContain('Pay figures could not be loaded');
  });

  it('shows the empty state for a shop with no staff', () => {
    state.payroll = payroll({ employees: [] });
    expect(html('/payroll', <Payroll />)).toContain('No employees yet');
  });

  // A server stall (gateway 504) is not an empty shop and not a refusal.
  it('a staff list that could not be read shows the error, never "No employees yet"', () => {
    state.payroll = payroll({ employees: [], error: "Couldn't reach the server. Nothing was changed. Try again." });
    const out = plain(html('/payroll', <Payroll />));
    expect(out).toContain("Couldn't reach the server. Nothing was changed. Try again.");
    expect(out).toContain('Try again');
    expect(out).not.toContain('No employees yet');
    expect(out).not.toContain('No staff yet');
    expect(out).not.toMatch(/upgrade|access|permission|plan/i);
    expect(plain(html('/payroll?tab=ATTENDANCE', <Payroll />))).not.toContain('No active employees');
  });

  it('pay figures the server could not work out say so plainly, with Try again', () => {
    state.preview = { data: null, loading: false, error: Object.assign(new Error("Couldn't reach the server. Nothing was changed. Try again."), { kind: 'connection' }), reload() {} };
    const out = plain(html('/payroll', <Payroll />));
    expect(out).toContain("Couldn't reach the server , so days, earned and pending are not shown. Nothing was changed. Try again.");
    expect(out).not.toMatch(/upgrade|access|permission/i);
  });

  it('opens on a deep-linked tab', () => {
    expect(html('/payroll?tab=HISTORY', <Payroll />)).toContain('No pay history');
    expect(html('/payroll?tab=ATTENDANCE', <Payroll />)).toContain('Salaried staff');
  });
});

describe('Employee profile', () => {
  beforeEach(() => { state.online = true; state.payroll = payroll(); state.preview = { data: { period: '2026-11', run, alreadyPaidRuns: [], mustConfirm: false }, loading: false, error: null, reload() {} }; });
  const route = '/payroll/employee/:employeeId';

  it('renders the overview from the server line', () => {
    const out = html('/payroll/employee/a?month=2026-11', <EmployeeProfile />, route);
    expect(out).toContain('Staff A');
    expect(out).toContain('Most recent pay');
    expect(out).toContain('Still to pay');
    expect(out).toContain('View salary statement');
    expect(out).toContain('aria-label="Tasks"');
    expect(out).toContain('Pay now · ₹15,000');
    expect(out).not.toContain('Advances');
    expect(out).not.toContain('Documents');
    expect(out).not.toContain('Leave balance');
  });

  it('lands old tab links on the matching sub-page', () => {
    const page = (tab) => html(`/payroll/employee/a?month=2026-11&tab=${tab}`, <EmployeeProfile />, route);
    expect(page('STATEMENT')).toContain('Pay › Salary statement');
    expect(page('statement')).toContain('Totals for the period');
    expect(page('PAYSLIPS')).toContain('Pay › Payslips');
    expect(page('ATTENDANCE')).toContain('Change marks');
    expect(page('DETAILS')).toContain('Show sensitive data');
    expect(page('OVERVIEW')).toContain('Most recent pay');
    expect(page('nonsense')).toContain('Most recent pay');
  });

  it('keeps the old overview pay breakdown on the Pay page', () => {
    const out = html('/payroll/employee/a?month=2026-11&tab=pay', <EmployeeProfile />, route);
    expect(out).toContain('November pay so far');
    expect(out).toContain('Salary earned');
    expect(out).toContain('Same calculation as Run payroll and the phone');
  });

  it('hides every money figure when Hide amounts is on, attendance stays', () => {
    const store = new Map([['bookledger.payroll.hideAmounts', '1']]);
    vi.stubGlobal('localStorage', { getItem: (k) => store.get(k) ?? null, setItem: (k, v) => store.set(k, v), removeItem: (k) => store.delete(k) });
    try {
      for (const tab of ['overview', 'pay', 'statement', 'payslips', 'details']) {
        const out = html(`/payroll/employee/a?month=2026-11&tab=${tab}`, <EmployeeProfile />, route);
        expect(out, tab).not.toMatch(/₹\d/);
        expect(out, tab).toContain('Amounts hidden');
      }
      const ov = html('/payroll/employee/a?month=2026-11', <EmployeeProfile />, route);
      expect(ov).toContain('₹ ••••••');
      expect(ov).toContain('>Pay now<');
      expect(ov).toContain('Attendance this month');
    } finally { vi.unstubAllGlobals(); }
  });

  it('still renders when browser storage throws', () => {
    vi.stubGlobal('localStorage', { getItem() { throw new Error('blocked'); }, setItem() { throw new Error('blocked'); }, removeItem() { throw new Error('blocked'); } });
    try {
      const out = html('/payroll/employee/a?month=2026-11', <EmployeeProfile />, route);
      expect(out).toContain('Hide amounts');
      expect(out).toContain('₹15,000');
    } finally { vi.unstubAllGlobals(); }
  });

  it('says when an employee does not exist', () => {
    expect(html('/payroll/employee/zz', <EmployeeProfile />, route)).toContain('Employee not found');
  });

  it('shows no pay figures for an inactive employee', () => {
    const out = html('/payroll/employee/b?month=2026-11', <EmployeeProfile />, route);
    expect(out).toContain('Inactive, not paid');
  });
});

// Approved offline-message board C, and pay history on the Payroll page.
describe('pay needs the internet', () => {
  beforeEach(() => { state.online = true; state.payroll = payroll(); state.preview = { data: { period: '2026-11', run, alreadyPaidRuns: [], mustConfirm: false }, loading: false, error: null, reload() {} }; });
  const route = '/payroll/employee/:employeeId';
  const offline = () => {
    state.online = false;
    state.payroll = payroll({ recordsError: offlineError(), recordsLoading: false });
    state.preview = { data: null, loading: false, error: offlineError(), reload() {} };
  };

  it('profile offline: the four figures say "Needs internet", calmly, with no figure, "—" or red bar', () => {
    offline();
    const out = html('/payroll/employee/a?month=2026-11', <EmployeeProfile />, route);
    const t = plain(out);
    expect((out.match(/data-testid="ni-block"/g) || []).length).toBe(4);
    for (const line of [
      'Connect to the internet to see the last payment.',
      'Connect to the internet to see what is owed.',
      'Connect to the internet to see pay for this year.',
      'Connect to the internet to see days present.',
    ]) expect(t).toContain(line);
    expect(t).toContain('Last pay run');
    expect(t).not.toContain('has not been paid in a pay run yet');
    expect(t).not.toContain('Pay figures not loaded');
    expect(t).not.toContain('could not be loaded');   // the red bar with the raw message
    expect(t).not.toContain('No pay runs yet');
    const cards = t.slice(t.indexOf('Most recent pay'));
    expect(cards).not.toMatch(/₹\s?\d/);
    // Name, pay rate and details still show.
    expect(t).toContain('Staff A');
    expect(t).toContain('₹15,000');
  });

  it('profile offline: Pay now and Print statement are held; Mark attendance stays', () => {
    offline();
    const out = html('/payroll/employee/a?month=2026-11', <EmployeeProfile />, route);
    expect((out.match(/data-testid="held-action"/g) || []).length).toBe(2);
    expect(out).toContain('Needs internet: this starts from pay figures that are not on this computer');
    expect(plain(out)).toContain('Mark attendance');
    expect(plain(out)).not.toContain('Try again');
  });

  it('profile online, pay runs did not load: "Did not load" with the reason, nothing held', () => {
    state.payroll = payroll({ recordsError: timeoutError(), recordsLoading: false });
    const out = html('/payroll/employee/a?month=2026-11', <EmployeeProfile />, route);
    const t = plain(out);
    expect(t).toContain('Did not load');
    expect(t).toContain('Details: no answer after 15 seconds');
    expect(t).not.toContain('has not been paid in a pay run yet');
    expect(out).not.toContain('data-testid="held-action"');
    // The month's own line came, so Still to pay shows its figure.
    expect(t).toContain('Pay now · ₹15,000');
  });

  it('profile: payslips need the internet too', () => {
    offline();
    const t = plain(html('/payroll/employee/a?month=2026-11&tab=payslips', <EmployeeProfile />, route));
    expect(t).toContain('Connect to the internet to see past pay runs');
    expect(t).toContain('Waiting for internet');
  });

  it('Payroll page offline: pay history and "Already paid" say so, not "No pay runs yet"', () => {
    offline();
    const hist = plain(html('/payroll?tab=HISTORY', <Payroll />));
    expect(hist).toContain('Connect to the internet to see past pay runs');
    expect(hist).not.toContain('No pay history');
    const main = plain(html('/payroll', <Payroll />));
    expect(main).toContain('Needs internet');
    expect(main).not.toContain('No pay runs yet this month');
    expect(main).not.toContain('Last pay run: none yet');
  });

  it('Payroll page online, pay runs did not load: the reason and Try again', () => {
    state.payroll = payroll({ recordsError: { message: 'permission denied for table payroll' }, recordsLoading: false });
    const hist = plain(html('/payroll?tab=HISTORY', <Payroll />));
    expect(hist).toContain('Pay history did not load');
    expect(hist).toContain('Try again');
    expect(hist).toContain('Details: permission denied for table payroll');
  });
});
