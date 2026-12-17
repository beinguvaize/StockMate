import { describe, it, expect, vi } from 'vitest';
import { readFileSync } from 'fs';
import { join, dirname } from 'path';
import { fileURLToPath } from 'url';

vi.mock('./supabase', () => ({ supabase: {} }));
vi.mock('../context/TenantContext', () => ({ useTenant: () => ({}) }));

import { PLANS, getPlanLimits } from './tenancy';
import { limitsFromUsage } from '../hooks/usePlanLimits';

const here = dirname(fileURLToPath(import.meta.url));

// The server is the source of truth (plan_limits() in 20270207). PLANS is for
// display only; this reads the migration so the two cannot drift.
describe('PLANS mirror the server plan_limits()', () => {
  const sql = readFileSync(join(here, '../../supabase/migrations/20270207_plan_limits_server.sql'), 'utf8');
  const fn = sql.slice(sql.indexOf('CREATE OR REPLACE FUNCTION public.plan_limits'));
  const casesOf = (line) => Object.fromEntries(
    [...line.matchAll(/WHEN '([A-Z]+)' THEN (\d+)/g)].map((m) => [m[1], Number(m[2])]));
  const [usersLine, billsLine] = fn.split('\n').filter((l) => /^\s+CASE k WHEN/.test(l));
  const serverUsers = casesOf(usersLine);
  const serverBills = casesOf(billsLine);
  const want = (map, plan) => (plan in map ? map[plan] : -1); // ELSE NULL = no limit

  it.each(['FREE', 'GROWTH', 'PRO', 'ENTERPRISE'])('%s', (plan) => {
    expect(PLANS[plan].maxUsers).toBe(want(serverUsers, plan));
    expect(PLANS[plan].maxInvoices).toBe(want(serverBills, plan));
  });

  it("owner's decision of 16 Dec 2026", () => {
    expect(getPlanLimits('GROWTH')).toEqual({ maxUsers: 1, maxInvoices: 300 });
    expect(getPlanLimits('PRO')).toEqual({ maxUsers: 3, maxInvoices: -1 });
    expect(getPlanLimits('ENTERPRISE')).toEqual({ maxUsers: -1, maxInvoices: -1 });
    expect(getPlanLimits('FREE')).toEqual({ maxUsers: 1, maxInvoices: 100 });
    expect(getPlanLimits('STARTER')).toEqual(getPlanLimits('GROWTH'));
  });
});

describe('limitsFromUsage (get_plan_usage -> usePlanLimits)', () => {
  it('takes the server figures; null limit means unlimited', () => {
    expect(limitsFromUsage({
      plan: 'PRO', bills_used: 412, bills_limit: null, users_active: 2, users_limit: 3,
      bills_warning: false, bills_over_limit_accepted: 0,
    }, 'GROWTH')).toEqual({
      plan: 'PRO', maxInvoices: -1, maxUsers: 3, invoiceCount: 412, userCount: 2,
      billsWarning: false, overLimitAccepted: 0,
    });
  });

  it('carries the 80% warning and the bills accepted over the limit', () => {
    const l = limitsFromUsage({
      plan: 'GROWTH', bills_used: 241, bills_limit: 300, users_active: 1, users_limit: 1,
      bills_warning: true, bills_over_limit_accepted: 2,
    }, 'GROWTH');
    expect(l.billsWarning).toBe(true);
    expect(l.overLimitAccepted).toBe(2);
    expect(l.maxInvoices).toBe(300);
  });

  it('before the answer: the plan in effect from PLANS, nothing used', () => {
    expect(limitsFromUsage(null, 'GROWTH')).toEqual({
      plan: 'GROWTH', maxInvoices: 300, maxUsers: 1, invoiceCount: 0, userCount: 0,
      billsWarning: false, overLimitAccepted: 0,
    });
  });
});
