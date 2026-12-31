import React from 'react';
import { describe, it, expect, vi } from 'vitest';

/**
 * Payroll moved from Growth to Pro. A Growth shop opening /payroll gets its
 * past pay read-only (an employee page: the upgrade screen naming Pro); Pro, Enterprise and a trial get the page; a Growth
 * shop the server grandfathers keeps it. The gate is the real one
 * (tenancy.tenantHasModule), as TenantContext wires it.
 */

const state = { tenant: null, payrollKept: null };
vi.mock('../context/AuthContext', () => ({
  useAuth: () => ({ session: {}, currentUser: { roles: ['ADMIN'] }, hasPermission: () => true, isOwner: true, loading: false }),
}));
vi.mock('../context/TenantContext', async () => {
  const { tenantHasModule } = await vi.importActual('../lib/tenancy.js');
  return {
    useTenant: () => ({
      currentTenant: state.tenant,
      isModuleAllowed: (k) => tenantHasModule(state.tenant, k, { payrollKept: state.payrollKept }),
      isModuleOn: () => true,
      businessType: 'RETAIL',
      loading: false,
    }),
  };
});

// The read-only page (its own tests: payroll/PayHistoryOnly.test.jsx).
vi.mock('../pages/payroll/PayHistoryOnly', () => ({ default: () => <div>PAST PAY ONLY</div> }));

globalThis.React = React;
const { renderToStaticMarkup } = await import('react-dom/server');
const { MemoryRouter } = await import('react-router-dom');
const { ProtectedRoute } = await import('./ProtectedRoute.jsx');

const open = (tenant, payrollKept = null, url = '/payroll') => {
  state.tenant = tenant;
  state.payrollKept = payrollKept;
  return renderToStaticMarkup(
    <MemoryRouter initialEntries={[url]}>
      <ProtectedRoute><div>PAYROLL PAGE</div></ProtectedRoute>
    </MemoryRouter>,
  ).replace(/<[^>]+>/g, ' ').replace(/\s+/g, ' ');
};

const inDays = (n) => new Date(Date.now() + n * 86400000).toISOString();

describe('the payroll page by plan', () => {
  it('a Growth shop gets its past pay read-only, not the payroll page (17 Dec)', () => {
    const html = open({ plan: 'GROWTH', status: 'ACTIVE' });
    expect(html).toContain('PAST PAY ONLY');
    expect(html).not.toContain('PAYROLL PAGE');
  });

  it('a Growth shop opening an employee page gets the upgrade screen, naming Pro', () => {
    const html = open({ plan: 'GROWTH', status: 'ACTIVE' }, null, '/payroll/employee/E1');
    expect(html).toContain('Upgrade Required');
    expect(html).toContain('UPGRADE TO PRO');
    expect(html).not.toContain('PAYROLL PAGE');
  });

  it('opens for Pro, Enterprise and a running trial', () => {
    for (const t of [
      { plan: 'PRO', status: 'ACTIVE' },
      { plan: 'ENTERPRISE', status: 'ACTIVE' },
      { plan: 'GROWTH', status: 'TRIAL', trial_end_date: inDays(30) },
    ]) {
      expect(open(t)).toContain('PAYROLL PAGE');
    }
  });

  it('keeps it open for a paying Growth shop the server grandfathers, and not one it does not', () => {
    // Skip once the sunset has passed: then no Growth shop keeps payroll.
    if (Date.now() >= new Date('2027-12-15T00:00:00Z').getTime()) return;
    const paying = { plan: 'GROWTH', status: 'ACTIVE', plan_paid_until: inDays(10) };
    expect(open(paying, true)).toContain('PAYROLL PAGE');
    expect(open(paying, false)).toContain('PAST PAY ONLY');
  });
});
