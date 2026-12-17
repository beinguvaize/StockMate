import { describe, it, expect, vi, beforeEach } from 'vitest';

vi.mock('./supabase', () => ({ supabase: { rpc: vi.fn() } }));
const store = await import('./planUsageStore.js');

/**
 * The shared get_plan_usage answer: when it reads (once per shop per app
 * load, focus at most every 10 minutes, forced after PLAN-03 / payment, on a
 * plan-field change only), and that a shop change never shows the previous
 * shop's answer or lets its late reply land.
 */
const deferred = () => { let resolve; let reject; const p = new Promise((a, b) => { resolve = a; reject = b; }); return { p, resolve, reject }; };

describe('planUsageStore', () => {
  let calls; let clock; let rpc;
  beforeEach(() => {
    calls = [];
    clock = 1_000_000;
    rpc = vi.fn(() => { const d = deferred(); calls.push(d); return d.p; });
    store.__reset({ rpcFn: rpc, nowFn: () => clock });
  });
  const settle = () => new Promise((r) => setTimeout(r, 0));

  it('one read per shop; the same shop and plan fields read nothing more', async () => {
    store.ensure('t1', 'PRO|ACTIVE|2026-12-10||');
    calls[0].resolve({ data: { locked: true } });
    await settle();
    store.ensure('t1', 'PRO|ACTIVE|2026-12-10||');
    store.ensure('t1', 'PRO|ACTIVE|2026-12-10||');
    expect(rpc).toHaveBeenCalledTimes(1);
    expect(store.getState()).toMatchObject({ tenantId: 't1', usage: { locked: true }, loading: false });
  });

  it('a plan-field change reads again; nothing else does', async () => {
    store.ensure('t1', 'PRO|ACTIVE|2026-12-10||');
    calls[0].resolve({ data: { locked: true } });
    await settle();
    store.ensure('t1', 'PRO|ACTIVE|2027-12-17||');
    expect(rpc).toHaveBeenCalledTimes(2);
  });

  it('focus re-reads at most once every 10 minutes', async () => {
    store.ensure('t1', 'x');
    calls[0].resolve({ data: { locked: false } });
    await settle();
    clock += 60_000;
    store.onFocus('t1');
    expect(rpc).toHaveBeenCalledTimes(1);
    clock += store.FOCUS_REREAD_MS;
    store.onFocus('t1');
    expect(rpc).toHaveBeenCalledTimes(2);
    store.onFocus('t1'); // still on the way: no second read
    expect(rpc).toHaveBeenCalledTimes(2);
  });

  it('PLAN-03 / payment force a read even right after one', async () => {
    store.ensure('t1', 'x');
    calls[0].resolve({ data: { locked: true } });
    await settle();
    store.refresh('t1');
    expect(rpc).toHaveBeenCalledTimes(2);
    calls[1].resolve({ data: { locked: false } });
    await settle();
    expect(store.getState().usage).toEqual({ locked: false });
  });

  it('shop change: the old answer goes at once and its late reply is ignored', async () => {
    store.ensure('t1', 'a');
    calls[0].resolve({ data: { locked: true } });
    await settle();
    store.refresh('t1'); // a read for t1 still on the way
    store.ensure('t2', 'b');
    expect(store.getState()).toMatchObject({ tenantId: 't2', usage: null, loading: true });
    expect(store.stateFor('t2').usage).toBeNull();
    calls[1].resolve({ data: { locked: true } }); // t1's late reply
    await settle();
    expect(store.getState()).toMatchObject({ tenantId: 't2', usage: null });
    calls[2].resolve({ data: { locked: false } });
    await settle();
    expect(store.getState()).toMatchObject({ tenantId: 't2', usage: { locked: false }, loading: false });
  });

  it('an older read finishing after a newer one does not overwrite it', async () => {
    store.ensure('t1', 'a');
    store.refresh('t1');
    calls[1].resolve({ data: { locked: false } });
    await settle();
    calls[0].resolve({ data: { locked: true } });
    await settle();
    expect(store.getState().usage).toEqual({ locked: false });
  });

  it('a thrown read ends loading, sets error and stays open (no unhandled rejection)', async () => {
    vi.spyOn(console, 'error').mockImplementation(() => {});
    const p = store.ensure('t1', 'a');
    calls[0].reject(new Error('network down'));
    await expect(p).resolves.toBeUndefined();
    expect(store.getState()).toMatchObject({ loading: false, usage: null });
    expect(store.getState().error.message).toBe('network down');
  });

  it('signed out: everything is dropped', async () => {
    store.ensure('t1', 'a');
    store.ensure(null);
    expect(store.getState()).toMatchObject({ tenantId: null, usage: null, loading: false });
  });
});
