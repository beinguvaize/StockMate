import React from 'react';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { installMiniDom } from '../test/miniDom.js';

/**
 * usePlanLimits carries the plan-ended lock (20270210) straight from
 * get_plan_usage, re-reads it when the shop row changes (a confirmed
 * payment reloads the row, so the lock drops without a page reload), and a
 * failed read never locks.
 */
const state = { tenant: null, answers: [] };
const rpc = vi.fn(async () => state.answers.shift() || { data: null, error: null });
vi.mock('../lib/supabase', () => ({ supabase: { rpc: (...a) => rpc(...a) } }));
vi.mock('../context/TenantContext', () => ({ useTenant: () => ({ currentTenant: state.tenant, currentTenantId: state.tenant?.id || null }) }));

globalThis.React = React;
const { usePlanLimits } = await import('./usePlanLimits.js');
const store = await import('../lib/planUsageStore.js');

describe('usePlanLimits: lock', () => {
  let dom; let root; let act; let seen;
  const Probe = () => { seen = usePlanLimits(); return null; };
  const render = async () => { await act(async () => { root.render(<Probe />); }); };

  beforeEach(async () => {
    dom = installMiniDom();
    ({ act } = await import('react'));
    const { createRoot } = await import('react-dom/client');
    root = createRoot(dom.container);
    rpc.mockClear();
    store.__reset({ rpcFn: () => rpc('get_plan_usage') });
    state.tenant = { id: 't1', plan: 'PRO', status: 'ACTIVE', plan_paid_until: '2026-12-10' };
    state.answers = [];
  });
  afterEach(async () => { await act(async () => root.unmount()); dom.cleanup(); vi.restoreAllMocks(); });

  it('locked as the server says, with the poster fields', async () => {
    state.answers.push({ data: { plan: 'PRO', locked: true, plan_state: 'ENDED', plan_ended_on: '2026-12-10', last_plan: 'PRO' }, error: null });
    await render();
    expect(rpc).toHaveBeenCalledWith('get_plan_usage');
    expect(seen.lock).toMatchObject({ locked: true, planState: 'ENDED', endedOn: '2026-12-10', lastPlan: 'PRO' });
  });

  it('switch off (locked false) and a failed read are both open', async () => {
    state.answers.push({ data: { plan: 'PRO', locked: false, plan_state: 'ENDED' }, error: null });
    await render();
    expect(seen.lock.locked).toBe(false);

    vi.spyOn(console, 'error').mockImplementation(() => {});
    state.answers.push({ data: null, error: { message: 'boom' } });
    await act(async () => { await seen.refetch(); });
    await act(async () => {});
    expect(seen.lock.locked).toBe(false);
    expect(seen.error).toEqual({ message: 'boom' });
  });

  it('a paid shop row re-reads and the lock drops without a reload', async () => {
    state.answers.push({ data: { locked: true, plan_state: 'ENDED' }, error: null });
    await render();
    expect(seen.lock.locked).toBe(true);
    expect(rpc).toHaveBeenCalledTimes(1);

    // Same row again: no extra read.
    await render();
    expect(rpc).toHaveBeenCalledTimes(1);

    // Payment confirmed: the row now runs to next year.
    state.tenant = { ...state.tenant, plan_paid_until: '2027-12-17' };
    state.answers.push({ data: { locked: false, plan_state: 'ACTIVE' }, error: null });
    await render();
    expect(rpc).toHaveBeenCalledTimes(2);
    expect(seen.lock.locked).toBe(false);
  });

  it('another shop: the old answer is gone at once, open until the new one lands', async () => {
    state.answers.push({ data: { locked: true }, error: null });
    await render();
    expect(seen.lock.locked).toBe(true);
    let release;
    rpc.mockImplementationOnce(() => new Promise((r) => { release = r; }));
    state.tenant = { id: 't2', plan: 'PRO', status: 'ACTIVE' };
    await render();
    expect(seen.lock.locked).toBe(false);
    expect(seen.loading).toBe(true);
    await act(async () => { release({ data: { locked: true }, error: null }); });
    expect(seen.lock.locked).toBe(true);
  });

  it('the lock object is stable between renders with the same answer', async () => {
    state.answers.push({ data: { locked: true }, error: null });
    await render();
    const first = seen.lock;
    await render();
    expect(seen.lock).toBe(first);
  });
});
