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
  const start = sql.indexOf('CREATE FUNCTION public.plan_limits');
  const fn = sql.slice(start);
  const casesOf = (line) => Object.fromEntries(
    [...line.matchAll(/WHEN '([A-Z]+)' THEN (\d+)/g)].map((m) => [m[1], Number(m[2])]));
  const [usersLine, billsLine] = fn.split('\n').filter((l) => /^\s+CASE k WHEN/.test(l));
  const serverUsers = casesOf(usersLine);
  const serverBills = casesOf(billsLine);
  const want = (map, plan) => (plan in map ? map[plan] : -1); // ELSE NULL = no limit

  it('found the function', () => { expect(start).toBeGreaterThan(-1); });

  it('Free is shown but not enforced on the server', () => {
    expect(fn.slice(0, fn.indexOf('$function$;'))).toMatch(/k <> 'FREE'/);
  });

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
  it('takes the server figures; null limit means unlimited (count not made)', () => {
    expect(limitsFromUsage({
      plan: 'PRO', bills_used: null, bills_limit: null, bills_left: null, users_active: 2,
      users_limit: 3, users_left: 1, bills_warning: false, bills_over_limit_accepted: 0,
    }, 'GROWTH')).toEqual({
      plan: 'PRO', maxInvoices: -1, maxUsers: 3, invoiceCount: 0, userCount: 2,
      billsWarning: false, overLimitAccepted: 0, enforced: true, billsLeft: null, usersLeft: 1,
    });
  });

  it('carries the 80% warning and the bills accepted over the limit', () => {
    const l = limitsFromUsage({
      plan: 'GROWTH', bills_used: 241, bills_limit: 300, users_active: 1, users_limit: 1,
      bills_warning: true, bills_over_limit_accepted: 2,
    }, 'GROWTH');
    expect(l.billsWarning).toBe(true);
    expect(l.overLimitAccepted).toBe(2);
    expect(l.billsLeft).toBeNull(); // not in this answer -> null, never a made-up 0
    expect(l.maxInvoices).toBe(300);
  });

  it('before the answer: the plan in effect from PLANS, nothing used', () => {
    expect(limitsFromUsage(null, 'GROWTH')).toEqual({
      plan: 'GROWTH', maxInvoices: 300, maxUsers: 1, invoiceCount: 0, userCount: 0,
      billsWarning: false, overLimitAccepted: 0, enforced: true, billsLeft: null, usersLeft: null,
    });
  });

  it('Free: numbers shown, not enforced (server answer and fallback)', () => {
    const l = limitsFromUsage({
      plan: 'FREE', bills_used: 151, bills_limit: 100, bills_left: null, bills_pct: null,
      users_active: 2, users_limit: 1, users_left: null, bills_warning: false, enforced: false,
    }, 'GROWTH');
    expect(l.billsLeft).toBeNull();
    expect(l.usersLeft).toBeNull();
    expect(l.maxInvoices).toBe(100);
    expect(l.maxUsers).toBe(1);
    expect(l.enforced).toBe(false);
    expect(limitsFromUsage(null, 'FREE').enforced).toBe(false);
  });
});
