import React, { act } from 'react';
import { describe, it, expect, vi, beforeAll, afterEach } from 'vitest';
import { installMiniDom } from '../../test/miniDom';

/** Plan & billing: logins and bills used, and what it says when they cannot be read. */
let answer;
const rpc = vi.fn(async () => answer);
const tenant = { id: 'T1', name: 'Test Shop', plan: 'GROWTH', status: 'ACTIVE' };
vi.mock('../../lib/supabase', () => ({ supabase: { rpc: (...a) => rpc(...a) } }));
vi.mock('../../context/AuthContext', () => ({ useAuth: () => ({ currentUser: { roles: ['STAFF'] } }) }));
vi.mock('../../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: 'T1', currentTenant: tenant, reloadTenant: async () => {} }) }));
vi.mock('./UpgradeDialog', () => ({ default: () => null, PlanChangeNote: () => null }));
vi.mock('../../lib/razorpayCheckout', () => ({ onlinePaymentAvailable: async () => false, setPlanAfterPeriod: async () => {}, getOpenRefunds: async () => [] }));

const growth = { plan: 'GROWTH', enforced: true, bills_used: 241, bills_limit: 300, users_active: 1, users_limit: 1 };
let root; let box; let PlanPanel; let createRoot;
beforeAll(async () => {
  installMiniDom();
  globalThis.IS_REACT_ACT_ENVIRONMENT = true;
  globalThis.React = React;
  ({ createRoot } = await import('react-dom/client'));
  ({ default: PlanPanel } = await import('./PlanPanel.jsx'));
});
afterEach(async () => { await act(async () => root.unmount()); vi.restoreAllMocks(); });
const walk = (n, pred, out = []) => { if (pred(n)) out.push(n); for (const c of n.childNodes || []) walk(c, pred, out); return out; };
const open = async (a) => {
  answer = a;
  box = document.createElement('div'); document.body.appendChild(box);
  root = createRoot(box);
  await act(async () => { root.render(<PlanPanel />); });
  return box.textContent;
};

describe('Plan & billing: what this shop has used', () => {
  it('logins and this month\'s bills, each beside its limit', async () => {
    const t = await open({ data: growth });
    expect(t).toContain('1 of 1');
    expect(t).toContain('Bills this month');
    expect(t).toContain('241 of 300');
  });
  it('a plan without a bill limit has no count to show', async () => {
    const t = await open({ data: { ...growth, plan: 'PRO', bills_used: null, bills_limit: null, users_limit: 3 } });
    expect(t).toContain('1 of 3');
    expect(t).toContain('This plan has no bill limit.');
    expect(t).not.toContain('could not be read');
  });
  it('a count that cannot be read is said, never shown as 0; Try again reads it', async () => {
    vi.spyOn(console, 'error').mockImplementation(() => {});
    const t = await open({ error: { message: 'no connection' } });
    expect(t).toContain('The number of logins could not be read.');
    expect(t).toContain('The number of bills could not be read.');
    expect(t).not.toMatch(/\b0 of/);
    answer = { data: growth };
    const again = walk(box, (n) => n.nodeName?.toUpperCase() === 'BUTTON' && n.textContent.includes('Try again'))[0];
    await act(async () => { again[Object.keys(again).find((k) => k.startsWith('__reactProps$'))].onClick({}); });
    expect(box.textContent).toContain('1 of 1');
    expect(box.textContent).not.toContain('could not be read');
  });
  it('the plan cards say bills: a counter bill counts too', async () => {
    const t = await open({ data: growth });
    expect(t).toContain('300 bills a month');
    expect(t).not.toContain('invoices a month');
  });

  // Made-up counts. Over the plan's numbers, the line under each count says so.
  it('a Free shop over its numbers: what Free includes and what this shop has', async () => {
    const t = await open({ data: { plan: 'FREE', enforced: false, bills_used: 120, bills_limit: 100, users_active: 2, users_limit: 1 } });
    expect(t).toContain('2 of 1');
    expect(t).toContain('Free includes 1 login. You have 2, and they keep working. Adding another needs a plan with more logins.');
    expect(t).toContain('120 of 100');
    expect(t).toContain('Free includes 100 bills a month. You have made 20 more this month. Counter bills and invoices both count.');
  });
  it('a Growth shop over says Growth and its own numbers', async () => {
    const t = await open({ data: { ...growth, users_active: 3, bills_used: 301 } });
    expect(t).toContain('Growth includes 1 login. You have 3, and they keep working.');
    expect(t).toContain('Growth includes 300 bills a month. You have made 1 more this month.');
  });
  it('at the numbers, not over them, the lines are as before', async () => {
    const t = await open({ data: { ...growth, bills_used: 300 } });
    expect(t).toContain('This plan allows 1 login.');
    expect(t).toContain('This plan includes 300 bills a month.');
    expect(t).not.toContain('keep working');
  });
});
