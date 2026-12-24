import React from 'react';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { installMiniDom } from '../test/miniDom.js';

/**
 * Transfer Stock and the van load / unload send an id with each move, keep it
 * while the answer is unknown and take a new one once it is confirmed, so a move
 * sent again after a lost answer is made once (20270276).
 */
const sent = [];
let answer;
const chain = new Proxy(() => chain, { get: (_t, k) => (k === 'then' ? (ok) => Promise.resolve({ data: [{ id: 'LOC' }], error: null }).then(ok) : chain) });
vi.mock('../lib/supabase', () => ({
  supabase: { from: () => chain, rpc: async (fn, p) => { sent.push([fn, p]); return answer; } },
  restRpc: vi.fn(), restInsert: vi.fn(), restUpdate: vi.fn(),
}));
vi.mock('./useFreshness', () => ({
  useFreshness: () => ({ savedCopy: false, updating: false, error: null, savedAt: null, freshIds: [], retry: () => {} }),
  useReadOwner: () => ({}), focusRefresh: () => {}, useReadStatus: () => ({ state: 'ok', savedAt: null, error: null, change: null }),
}));
vi.mock('../context/OfflineContext', () => ({ useOffline: () => ({ online: true }) }));
vi.mock('../context/AuthContext', () => ({ useAuth: () => ({ currentUser: { id: 'u1' } }) }));
vi.mock('../lib/realtime', () => ({ realtimeEnabled: () => false }));
vi.mock('./useRefetchOnFocus', () => ({ default: () => {} }));

globalThis.React = React;
const { useOperations } = await import('./useOperations.js');
const { useInventory } = await import('./useInventory.js');

const LOST = { data: null, status: 504, error: { message: '' } };
const MOVED = { data: true, status: 200, error: null };
const ALREADY = { data: false, status: 200, error: null };

let dom; let root; let act;
beforeEach(async () => {
  sent.length = 0;
  dom = installMiniDom();
  ({ act } = await import('react'));
  const { createRoot } = await import('react-dom/client');
  root = createRoot(dom.container);
});
afterEach(async () => { await act(async () => root.unmount()); dom.cleanup(); });

const mount = async (hook) => {
  const out = {};
  const Probe = () => { out.v = hook('t1'); return null; };
  await act(async () => { root.render(<Probe />); });
  return async (reply, run) => { answer = reply; let r; await act(async () => { r = await run(out.v); }); return r; };
};
const ids = () => sent.map(([fn, p]) => { expect(fn).toBe('transfer_inventory_atomic'); return p.p_op_id; });

describe('one id per move, kept until the server answers', () => {
  it.each([
    ['load', (o) => o.loadVan('V1', [{ productId: 'p1', quantity: 3 }])],
    ['unload', (o) => o.unloadVan('V1', [{ productId: 'p1', quantity: 3 }])],
  ])('van %s', async (_name, run) => {
    const go = await mount(useOperations);
    expect(await go(LOST, run)).toMatchObject({ success: false, unconfirmed: ['p1'] });
    expect(await go(ALREADY, run)).toMatchObject({ success: true, already: ['p1'] });
    expect(await go(MOVED, run)).toEqual({ success: true, transferred: 1, errors: [] });
    const [a, b, c] = ids();
    expect(a).toMatch(/^[0-9a-f-]{36}$/);
    expect(b).toBe(a);
    expect(c).not.toBe(a);
  });

  it('Transfer Stock: another note is the same move, another amount is not', async () => {
    const go = await mount(useInventory);
    const run = (qty, note) => (o) => o.transferStock('p1', 'L1', 'L2', qty, { note });
    expect((await go(LOST, run(3, 'a'))).error.status).toBe(504);
    expect(await go(ALREADY, run(3, 'b'))).toEqual({ error: null, already: true });
    expect(await go(MOVED, run(3, 'b'))).toEqual({ error: null });
    await go(LOST, run(3)); await go(LOST, run(4));
    const [a, b, c, d, e] = ids();
    expect(b).toBe(a);
    expect(new Set([a, c, d, e]).size).toBe(4);
  });
});
