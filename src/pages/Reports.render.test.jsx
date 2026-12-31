import React from 'react';
import { describe, it, expect, vi, beforeEach } from 'vitest';
import { renderToStaticMarkup } from 'react-dom/server';
import { MemoryRouter } from 'react-router-dom';

/**
 * Smoke test: the Reports hub draws its trail, group chips and picker, and
 * keeps the permission filter. Figures belong to each report.
 */
const state = { perms: null, plan: null, roles: null, mods: null };
vi.mock('../lib/supabase', () => ({ supabase: { from: () => ({}), rpc: async () => ({ data: [] }), channel: () => ({ on: () => ({ subscribe: () => ({}) }) }), removeChannel() {} } }));
vi.mock('../context/AuthContext', () => ({ useAuth: () => ({ hasPermission: (p) => !state.perms || state.perms.includes(p), currentUser: { id: 'u1', roles: state.roles || ['OWNER'] } }) }));
vi.mock('../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: 't1', businessProfile: { currencySymbol: '₹', name: 'Sample Shop' }, currentTenant: {},
  planInEffect: state.plan,
  // Module gate as TenantContext: PLANS modules of the plan, plus any granted (the payroll grandfather).
  isModuleAllowed: (m) => !state.plan || (state.mods || []).includes(m) || PLANS_FOR_TEST[state.plan].modules.includes(m) }) }));
vi.mock('../context/NotificationContext', () => ({ useNotifications: () => ({ addNotification() {} }) }));

globalThis.React = React;
const { PLANS: PLANS_FOR_TEST } = await import('../lib/tenancy');
const { default: Reports } = await import('./Reports.jsx');
const html = (url = '/reports') => renderToStaticMarkup(<MemoryRouter initialEntries={[url]}><Reports /></MemoryRouter>);

describe('Reports hub', () => {
  beforeEach(() => { state.perms = null; });

  it('/reports opens on the reports home, every report on one page', () => {
    const out = html();
    expect(out).toContain('Search reports');
    expect(out).toMatch(/All \d+ reports in one place/);
    expect(out).not.toContain('Breadcrumb');
    expect(out).toContain('Business Report');
  });

  it('?tab=BUSINESS opens the Business Report with the trail, chips and picker', () => {
    const out = html('/reports?tab=BUSINESS');
    expect(out).toContain('Breadcrumb');
    expect(out).toContain('Business Report');
    expect(out).toContain('Operations');
    expect(out).toContain('Accounting');
    expect(out).toContain('GST');
    expect(out).toContain('All reports');
    expect(out).toMatch(/Operations<b[^>]*>22<\/b>/);
  });

  it('drops groups the person cannot see', () => {
    state.perms = ['sales'];
    const out = html('/reports?tab=BUSINESS');
    expect(out).toContain('Operations');
    expect(out).not.toContain('Accounting');
    expect(out).toMatch(/Operations<b[^>]*>6<\/b>/);
  });
});

describe('Reports split: Growth sees basic reports, Pro reports are locked', () => {
  beforeEach(() => { state.perms = null; state.plan = null; state.roles = null; state.mods = null; });

  it('Growth: the hub shows every report, the Pro ones with a lock and "Pro"', () => {
    state.plan = 'GROWTH';
    const out = html();
    const locked = out.match(/data-locked="true"/g) || [];
    // 15 detailed reports + Deliveries (vehicles) + Staff & Payroll (payroll)
    expect(locked.length).toBe(17);
    expect(out).toContain('Balance Sheet, needs the Pro plan');
    expect(out).not.toContain('Business Report, needs');
    expect(out).not.toContain('Profit &amp; Loss, needs');
  });

  it('Growth, direct link to a Pro report: name, purpose, the plan line, no report mounted', () => {
    state.plan = 'GROWTH';
    state.roles = ['OWNER'];
    const out = html('/reports?tab=BALANCE_SHEET');
    expect(out).toContain('data-testid="report-locked"');
    expect(out).toContain('Balance Sheet');
    expect(out).toContain('Assets, liabilities, equity');
    expect(out).toContain('This report is on the Pro plan.');
    expect(out).toContain('>Upgrade<');
    expect(out).not.toContain('Ask the owner');
  });

  it('staff see "Ask the owner", not Upgrade', () => {
    state.plan = 'GROWTH';
    state.roles = ['STAFF'];
    const out = html('/reports?tab=GENERAL_LEDGER');
    expect(out).toContain('This report is on the Pro plan.');
    expect(out).toContain('Ask the owner');
    expect(out).not.toContain('>Upgrade<');
  });

  it('Growth opens a basic report as before', () => {
    state.plan = 'GROWTH';
    const out = html('/reports?tab=FINANCIALS');
    expect(out).not.toContain('report-locked');
  });

  it('Pro (and a trial, which is Pro) and Enterprise see everything', () => {
    for (const p of ['PRO', 'ENTERPRISE']) {
      state.plan = p;
      expect(html()).not.toContain('data-locked');
      expect(html('/reports?tab=BALANCE_SHEET')).not.toContain('report-locked');
    }
  });

  it('a Growth shop that keeps payroll opens Staff & Payroll', () => {
    state.plan = 'GROWTH';
    state.mods = ['payroll'];
    const out = html('/reports?tab=HR');
    expect(out).not.toContain('report-locked');
  });
});

describe('Reports split: plan not known yet, and the hub order (17 Dec)', () => {
  beforeEach(() => { state.perms = null; state.plan = null; state.roles = null; state.mods = null; });

  it('a hard load of a Pro report while the shop is loading waits: no report, no lock screen', () => {
    state.plan = null;
    const out = html('/reports?tab=GENERAL_LEDGER');
    expect(out).toContain('data-testid="report-plan-pending"');
    expect(out).not.toContain('report-locked');
  });
  it('a basic report opens while the plan is loading', () => {
    state.plan = null;
    const out = html('/reports?tab=BUSINESS');
    expect(out).not.toContain('report-plan-pending');
  });
  it('once the plan is Growth the same link shows the lock screen', () => {
    state.plan = 'GROWTH';
    const out = html('/reports?tab=GENERAL_LEDGER');
    expect(out).toContain('report-locked');
    expect(out).not.toContain('report-plan-pending');
  });
  it('Growth hub: in each section the open reports come first, then the locked ones', () => {
    state.plan = 'GROWTH';
    const out = html();
    for (const sec of out.split('<section').slice(1)) {
      const flags = [...sec.matchAll(/<button data-card[^>]*?(data-locked="true")?[^>]*>/g)].map((m) => !!m[1]);
      const firstLocked = flags.indexOf(true);
      if (firstLocked >= 0) expect(flags.slice(firstLocked).every(Boolean)).toBe(true);
    }
    expect(out).toContain('22 reports · 11 on Pro');
    expect(out).toContain('9 reports · 6 on Pro');
    expect(out).toMatch(/GST<\/h3><small[^>]*>4 reports<\/small>/);
  });
  it('Pro hub: no "on Pro" note', () => {
    state.plan = 'PRO';
    expect(html()).not.toContain('on Pro<');
  });
});
