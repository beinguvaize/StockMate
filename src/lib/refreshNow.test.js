import { describe, it, expect, vi } from 'vitest';
import { createRefreshNow } from './refreshNow.js';
import { createTableStore } from './tableStore.js';

/**
 * "Refresh now" in the web top bar: the shared store's on-screen lists and
 * every page listening (the Dashboard), one answer with the server's reason.
 */

const fakeStore = (res = { ok: true, error: null, count: 1 }) => ({ reloadOnScreen: vi.fn(async () => res) });

describe('refreshNow', () => {
  it('re-reads the lists on screen and runs every page listener once', async () => {
    const store = fakeStore();
    const r = createRefreshNow({ store });
    const page = vi.fn();
    r.onRefreshNow(page);
    expect(await r.run()).toEqual({ ok: true, error: null });
    expect(store.reloadOnScreen).toHaveBeenCalledTimes(1);
    expect(page).toHaveBeenCalledTimes(1);
  });

  it('a page that left is not called', async () => {
    const r = createRefreshNow({ store: fakeStore() });
    const page = vi.fn();
    const off = r.onRefreshNow(page);
    off();
    await r.run();
    expect(page).not.toHaveBeenCalled();
  });

  it('a list that failed gives the server\'s reason, and it is logged', async () => {
    const err = vi.spyOn(console, 'error').mockImplementation(() => {});
    const r = createRefreshNow({ store: fakeStore({ ok: false, error: 'Failed to fetch', count: 2 }) });
    expect(await r.run()).toEqual({ ok: false, error: 'Failed to fetch' });
    expect(err).toHaveBeenCalled();
    err.mockRestore();
  });

  it('a page listener that rejects gives its reason too', async () => {
    const err = vi.spyOn(console, 'error').mockImplementation(() => {});
    const r = createRefreshNow({ store: fakeStore() });
    r.onRefreshNow(async () => { throw new Error('permission denied for function get_account_balances'); });
    expect(await r.run()).toEqual({ ok: false, error: 'permission denied for function get_account_balances' });
    err.mockRestore();
  });

  it('with the real store: a page forcing the same list joins the read in flight (one request)', async () => {
    const store = createTableStore({ now: () => 1_000_000, setTimer: (fn) => setTimeout(fn, 0) });
    store.setScope({ userId: 'u', tenantId: 't' });
    const fetch = vi.fn(async () => ({ data: [{ id: 'a', tenant_id: 't' }], error: null }));
    const owner = {};
    await store.read('products', { table: 'products', tenantId: 't', fetch, reuse: true, owner, onRefresh: () => {} });
    const r = createRefreshNow({ store });
    // The Dashboard's refetchAll: a forced read of the same list.
    r.onRefreshNow(() => store.read('products', { table: 'products', tenantId: 't', fetch, owner, onRefresh: () => {} }));
    expect((await r.run()).ok).toBe(true);
    expect(fetch).toHaveBeenCalledTimes(2);   // the first open + ONE refresh read
  });
});

describe('readers: reads the shared store does not hold (ledger, Day Book, reports, Dashboard figures)', () => {
  const clockStore = () => {
    let t = 1_000;
    const timers = [];
    return {
      now: () => t, tick: (ms) => { t += ms; },
      setTimer: (fn, ms) => { if (ms <= 1000) { return setTimeout(fn, 0); } const h = { fn, at: t + ms }; timers.push(h); return h; },
      clearTimer: (h) => { const i = timers.indexOf(h); if (i >= 0) timers.splice(i, 1); else clearTimeout(h); },
      fire: () => { for (const h of timers.splice(0)) h.fn(); },
    };
  };
  const emptyStore = { reloadOnScreen: async () => ({ ok: true, error: null, count: 0 }), onScreenReadAt: () => null, hasOnScreen: () => false };

  it('a read counts only when it is seen to finish without an error', () => {
    const c = clockStore();
    const pr = createRefreshNow({ store: emptyStore, now: c.now });
    const r = pr.createReader();
    pr.addReader(r);
    r.report({ refetch: vi.fn(), loading: false, error: null });
    expect(pr.readAt()).toBeNull();            // never seen loading: unknown
    r.report({ refetch: vi.fn(), loading: true });
    c.tick(500);
    r.report({ refetch: vi.fn(), loading: false, error: 'permission denied' });
    expect(pr.readAt()).toBeNull();            // failed: still unknown
    c.tick(500);
    r.report({ refetch: vi.fn(), loading: false, error: null });
    expect(pr.readAt()).toBe(2_000);           // the error cleared: read now
  });

  it('Last updated is the oldest of the store lists and every reader; one unknown reader makes it unknown', () => {
    const c = clockStore();
    const store = { ...emptyStore, onScreenReadAt: () => 1_500, hasOnScreen: () => true };
    const pr = createRefreshNow({ store, now: c.now });
    const a = pr.createReader(); const b = pr.createReader();
    pr.addReader(a);
    a.report({ loading: true }); a.report({ loading: false });          // read at 1000
    expect(pr.readAt()).toBe(1_000);
    const off = pr.addReader(b);
    expect(pr.readAt()).toBeNull();
    off();                                                             // that screen closed
    expect(pr.readAt()).toBe(1_000);
  });

  it('a store list on screen that was never read makes it unknown, even with readers known', () => {
    const pr = createRefreshNow({ store: { ...emptyStore, hasOnScreen: () => true } });
    expect(pr.readAt()).toBeNull();
  });

  it('Refresh now re-reads every reader; success moves its time', async () => {
    const c = clockStore();
    const pr = createRefreshNow({ store: emptyStore, now: c.now, setTimer: c.setTimer, clearTimer: c.clearTimer });
    const r = pr.createReader();
    const refetch = vi.fn(async () => {});
    pr.addReader(r);
    r.report({ refetch, loading: true }); r.report({ refetch, loading: false });
    c.tick(60_000);
    expect(await pr.run()).toEqual({ ok: true, error: null });
    expect(refetch).toHaveBeenCalledTimes(1);
    expect(pr.readAt()).toBe(61_000);
  });

  it('a reader that fails gives the server\'s reason and keeps its old time', async () => {
    const err = vi.spyOn(console, 'error').mockImplementation(() => {});
    const c = clockStore();
    const pr = createRefreshNow({ store: emptyStore, now: c.now, setTimer: c.setTimer, clearTimer: c.clearTimer });
    const r = pr.createReader();
    const refetch = vi.fn(async () => { r.report({ refetch, loading: false, error: { message: 'permission denied for function get_account_balances' } }); });
    pr.addReader(r);
    r.report({ refetch, loading: true }); r.report({ refetch, loading: false });
    c.tick(5_000);
    expect(await pr.run()).toEqual({ ok: false, error: 'permission denied for function get_account_balances' });
    expect(pr.readAt()).toBe(1_000);
    err.mockRestore();
  });

  it('a reader still loading is waited for; one that never answers fails plainly', async () => {
    const err = vi.spyOn(console, 'error').mockImplementation(() => {});
    const c = clockStore();
    const pr = createRefreshNow({ store: emptyStore, now: c.now, setTimer: c.setTimer, clearTimer: c.clearTimer });
    const r = pr.createReader();
    const refetch = vi.fn(() => { r.report({ refetch, loading: true }); });
    pr.addReader(r);
    r.report({ refetch, loading: false });
    const p = pr.run();
    await flush();
    c.fire();                                   // READER_WAIT_MS passes
    expect(await p).toEqual({ ok: false, error: 'The server did not answer in time.' });
    err.mockRestore();
  });
});

const flush = async (n = 6) => { for (let i = 0; i < n; i++) await new Promise((r) => setTimeout(r, 0)); };
