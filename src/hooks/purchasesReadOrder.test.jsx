import React, { act } from 'react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { installMiniDom } from '../test/miniDom';

/** The Purchases list is read again after a save: an answer asked for earlier never replaces a later one. */
const state = vi.hoisted(() => ({ localFirst: false, reads: null }));
vi.mock('../lib/offline/mode.js', async (orig) => ({ ...(await orig()), localFirstEnabled: () => state.localFirst }));
vi.mock('../lib/offline/hookAdapter', () => ({
  // Each read of the bills waits until the test answers it.
  readCacheThenRevalidate: (table, _q, onRefresh) => {
    if (table !== 'purchases') return Promise.resolve([]);
    return new Promise((ok) => {
      const read = { answer: (id) => (state.localFirst ? onRefresh([{ id }]) : ok([{ id }])) };
      state.reads.push(read);
      if (state.localFirst) ok([{ id: 'copy' }]);
    });
  },
  isElectron: () => false, fetchWithCache: async () => ({ data: [] }),
}));
const chain = new Proxy(() => chain, { get: (_t, k) => (k === 'then' ? (ok) => Promise.resolve({ data: [], error: null }).then(ok) : chain) });
vi.mock('../lib/supabase', () => ({ supabase: chain, restRpc: vi.fn(), restInsert: vi.fn(), restUpdate: vi.fn() }));
vi.mock('../context/AuthContext', () => ({ useAuth: () => ({ currentUser: { id: 'u1' } }) }));
vi.mock('../lib/realtime', () => ({ realtimeEnabled: () => false }));
vi.mock('./useRefetchOnFocus', () => ({ default: () => {} }));
vi.mock('./useFreshness', () => ({ useFreshness: () => ({}), useReadOwner: () => null, focusRefresh: () => {} }));

let dom; let root; let hook;
const settle = (fn) => act(async () => { await fn?.(); await new Promise((r) => { setTimeout(r, 5); }); });
beforeEach(async () => {
  dom = installMiniDom(); globalThis.IS_REACT_ACT_ENVIRONMENT = true; state.reads = [];
});
afterEach(async () => { await act(async () => root.unmount()); dom.cleanup(); });
const open = async (localFirst) => {
  state.localFirst = localFirst;
  const { createRoot } = await import('react-dom/client');
  const { usePurchases } = await import('./usePurchases.js');
  const Probe = () => { const h = usePurchases('A'); React.useEffect(() => { hook = h; }); return null; };
  root = createRoot(dom.container);
  await settle(() => root.render(<Probe />));
  await settle(() => state.reads[0].answer('opened'));
};
const shown = () => hook.purchases.map((r) => r.id);

describe.each([['server first', false], ['this computer first', true]])('%s', (_n, localFirst) => {
  it('the answer from before the save comes last: the list stays as it is after the save', async () => {
    await open(localFirst);
    await settle(() => { hook.refetch(); hook.refetch(); });
    await settle(() => state.reads[2].answer('after'));
    await settle(() => state.reads[1].answer('before'));
    expect(shown()).toEqual(['after']);
  });

  it('in order: each one shows', async () => {
    await open(localFirst);
    await settle(() => { hook.refetch(); hook.refetch(); });
    await settle(() => state.reads[1].answer('before'));
    expect(shown()).toEqual(['before']);
    await settle(() => state.reads[2].answer('after'));
    expect(shown()).toEqual(['after']);
  });
});
