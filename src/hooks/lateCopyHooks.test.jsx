import React from 'react';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';

/**
 * Every hook that shows this device's copy first, with one copy that arrives
 * after the server's answer: the server's rows stay.
 */
const state = { localFirst: true, onRefresh: true, reading: 0 };
const ID = (id) => [{ id, name: id }];
vi.mock('../lib/offline/mode.js', async (orig) => ({ ...(await orig()), localFirstEnabled: () => state.localFirst }));
vi.mock('../lib/offline/hookAdapter', () => ({
  readCacheThenRevalidate: async (_t, _q, onRefresh) => {
    state.reading += 1;
    if (state.onRefresh) onRefresh(ID('server'));
    await new Promise((r) => setTimeout(r, 20));
    state.reading -= 1;
    return ID('returned');
  },
  isElectron: () => false, fetchWithCache: async () => ({ data: [] }),
}));
const chain = new Proxy(() => chain, { get: (_t, k) => (k === 'then' ? (ok) => Promise.resolve({ data: [], error: null }).then(ok) : chain) });
vi.mock('../lib/supabase', () => ({ supabase: chain, restRpc: vi.fn(), restInsert: vi.fn(), restUpdate: vi.fn() }));
vi.mock('../context/AuthContext', () => ({ useAuth: () => ({ currentUser: { id: 'u1' } }) }));
vi.mock('../lib/realtime', () => ({ realtimeEnabled: () => false }));
vi.mock('./useRefetchOnFocus', () => ({ default: () => {} }));
vi.mock('./useFreshness', () => ({ useFreshness: () => ({}), useReadOwner: () => null, focusRefresh: () => {} }));

const { installMiniDom } = await import('../test/miniDom.js');
const { useInventory } = await import('./useInventory.js');
const { usePeople } = await import('./usePeople.js');
const { useFinance } = await import('./useFinance.js');
const { usePurchases } = await import('./usePurchases.js');

const HOOKS = {
  useInventory: [useInventory, ['products', 'productCategories', 'inventoryBalances', 'inventoryLocations']],
  usePeople: [(t) => usePeople(t, { employees: true }), ['clients', 'suppliers', 'employees', 'users']],
  useFinance: [useFinance, ['expenses', 'dayBook', 'clientPayments', 'purchases', 'supplierPayments']],
  usePurchases: [usePurchases, ['purchases', 'suppliers', 'purchaseReturns', 'supplierPayments']],
};

let dom; let root; let act;
beforeEach(() => { dom = installMiniDom(); state.localFirst = true; state.onRefresh = true; });
afterEach(async () => { await act(async () => root.unmount()); dom.cleanup(); });

const shown = async (hook, lists) => {
  const { createRoot } = await import('react-dom/client');
  ({ act } = await import('react'));
  let out;
  const Probe = () => { out = hook('A'); return null; };
  root = createRoot(dom.container);
  await act(async () => { root.render(<Probe />); });
  // Until every read has returned, however busy the machine is, and a moment more.
  await act(async () => {
    do { await new Promise((r) => setTimeout(r, 30)); } while (state.reading);
    await new Promise((r) => setTimeout(r, 30));
  });
  return Object.fromEntries(lists.map((l) => [l, out[l]?.map((r) => r.id).join()]));
};
const all = (lists, id) => Object.fromEntries(lists.map((l) => [l, id]));

describe.each(Object.entries(HOOKS))('%s', (_name, [hook, lists]) => {
  it("a late copy never replaces the server's rows", async () => {
    expect(await shown(hook, lists)).toEqual(all(lists, 'server'));
  });
  it('the copy shows when the server has not answered', async () => {
    state.onRefresh = false;
    expect(await shown(hook, lists)).toEqual(all(lists, 'returned'));
  });
  it('a shop that is not local-first: what the read returns is the server, and it shows', async () => {
    state.localFirst = false;
    expect(await shown(hook, lists)).toEqual(all(lists, 'returned'));
  });
});
