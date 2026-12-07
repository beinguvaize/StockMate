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
