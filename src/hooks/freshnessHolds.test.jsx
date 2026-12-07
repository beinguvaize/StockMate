import React from 'react';
import { describe, it, expect, vi, beforeAll, afterAll, beforeEach } from 'vitest';
import { renderToStaticMarkup } from 'react-dom/server';
import { installMiniDom } from '../test/miniDom.js';

/**
 * The visible half of the staleness contract, mounted for real (miniDom):
 *   - Adjust stock / Transfer stock and client payments are held while the
 *     figures are a saved copy, and nothing is sent; they go through once the
 *     copy is confirmed.
 *   - A shop switch never shows the previous shop's rows, not for one render.
 *   - The top-bar pill's three states and their exact words.
 */

// What the store reports for every list (set per test).
const fresh = { value: { savedCopy: false, updating: false, error: null, savedAt: null, freshIds: [], retry: () => {} } };
vi.mock('./useFreshness', () => ({
  useFreshness: () => fresh.value,
  useReadOwner: () => ({}),
  focusRefresh: () => {},
  useReadStatus: () => ({ state: 'ok', savedAt: null, error: null, change: null }),
}));

// A server per shop; each shop's product read can be held open.
const pendingFor = {};
const sent = [];
const sentParams = [];
const rowsFor = (t) => [{ id: `${t}-p1`, tenant_id: t, name: `${t} item`, stock: '1' }];
const chain = () => {
  const f = {};
  const b = {
    select() { return b; }, is() { return b; }, order() { return b; }, limit() { return b; }, in() { return b; },
    eq(col, v) { f[col] = v; return b; },
    range() { return b; },
    then(res, rej) {
      const t = f.tenant_id;
      const answer = () => ({ data: f.table === 'products' ? rowsFor(t) : [], error: null });
      const p = pendingFor[t] ? pendingFor[t].then(answer) : Promise.resolve(answer());
      return p.then(res, rej);
    },
  };
  return { b, f };
};
vi.mock('../lib/supabase', () => ({
  supabase: {
    from: (table) => { const { b, f } = chain(); f.table = table; return b; },
    rpc: async (fn) => { sent.push(fn); return { data: null, error: null }; },
    channel: () => ({ on() { return this; }, subscribe() { return this; } }),
    removeChannel: () => {},
  },
  restRpc: async (fn, params) => { sent.push(fn); sentParams.push([fn, params]); return { data: null, error: null }; },
  restInsert: async () => ({ error: null }),
  restUpdate: async () => ({ error: null }),
}));
vi.mock('../lib/realtime', () => ({ realtimeEnabled: () => false }));
vi.mock('../context/AuthContext', () => ({ useAuth: () => ({ currentUser: { id: 'u1' } }) }));

let dom; let root; let act;
let useInventory; let usePeople; let StatusPill; let pillView;

beforeAll(async () => {
  dom = installMiniDom();
  globalThis.React = React;
  ({ act } = await import('react'));
  const { createRoot } = await import('react-dom/client');
  ({ useInventory } = await import('./useInventory'));
  ({ usePeople } = await import('./usePeople'));
  ({ StatusPill } = await import('../components/UpdatingState'));
  ({ pillView } = await import('../lib/updatingView'));
  root = createRoot(dom.container);
});
afterAll(() => { try { act(() => root.unmount()); } catch (_) { /* gone */ } dom.cleanup(); });
beforeEach(() => { sent.length = 0; sentParams.length = 0; for (const k of Object.keys(pendingFor)) delete pendingFor[k]; });

const flush = () => act(async () => { await new Promise((r) => setTimeout(r, 10)); });
const SAVED = { savedCopy: true, updating: true, error: null, savedAt: Date.UTC(2026, 10, 30, 4, 42), freshIds: [], retry: () => {} };
const CURRENT = { savedCopy: false, updating: false, error: null, savedAt: null, freshIds: [], retry: () => {} };

describe('held while the figures are a saved copy', () => {
  it('Adjust stock and Transfer stock wait, send nothing, then go through once confirmed', async () => {
    const out = {};
    function Probe() { const v = useInventory('shop-a'); React.useEffect(() => { out.inv = v; }); return null; }
    fresh.value = SAVED;
    await act(async () => { root.render(<Probe />); });
    await flush();
    expect(out.inv.stockHold.held).toBe(true);
    const a = await out.inv.adjustStock('p1', -2, 'count', null);
    const t = await out.inv.transferStock('p1', 'L1', 'L2', 1);
    expect(a.held).toBe(true);
    expect(a.error.message).toMatch(/latest figures/);
    expect(t.held).toBe(true);
    expect(sent).toEqual([]);                                  // nothing reached the server

    fresh.value = CURRENT;
    await act(async () => { root.render(<Probe />); });
    expect(out.inv.stockHold.held).toBe(false);
    await act(async () => { await out.inv.adjustStock('p1', -2, 'count', null); });
    expect(sent).toContain('adjust_inventory_atomic');
    // Each adjustment carries its own op id, so the server can drop a resend (20270105).
    await act(async () => { await out.inv.adjustStock('p1', -2, 'count', null); });
    const ids = sentParams.filter(([fn]) => fn === 'adjust_inventory_atomic').map(([, p]) => p.p_op_id);
    expect(ids).toHaveLength(2);
    ids.forEach((id) => expect(id).toMatch(/^[0-9a-f-]{36}$/));
    expect(ids[0]).not.toBe(ids[1]);
    await act(async () => { root.render(null); });
  });

  it('a failed refresh keeps stock adjustment held with the Try again wording', async () => {
    const out = {};
    function Probe() { const v = useInventory('shop-a'); React.useEffect(() => { out.inv = v; }); return null; }
    fresh.value = { ...SAVED, updating: false, error: 'JWT expired' };
    await act(async () => { root.render(<Probe />); });
    expect(out.inv.stockHold).toMatchObject({ held: true, failed: true });
    expect(out.inv.stockHold.reason).toMatch(/Try again/);
    await act(async () => { root.render(null); });
  });

  it('recording, editing and deleting a client payment wait too', async () => {
    const out = {};
    function Probe() { const v = usePeople('shop-a'); React.useEffect(() => { out.ppl = v; }); return null; }
    fresh.value = SAVED;
    await act(async () => { root.render(<Probe />); });
    await flush();
    expect((await out.ppl.recordClientPayment('c1', 100, '2026-11-30', '', [], 'CASH')).held).toBe(true);
    expect((await out.ppl.editClientPayment('cp1', { amount: 50 })).held).toBe(true);
    expect((await out.ppl.deleteClientPayment('cp1')).held).toBe(true);
    expect(sent).toEqual([]);
    fresh.value = CURRENT;
    await act(async () => { root.render(null); });
  });
});

describe('shop switch', () => {
  it('never shows the previous shop\'s rows, not even for one render', async () => {
    const seen = [];
    function Probe({ t }) { const { products } = useInventory(t); seen.push([t, products.map((p) => p.tenant_id)]); return null; }
    fresh.value = CURRENT;
    await act(async () => { root.render(<Probe t="shop-a" />); });
    await flush();
    expect(seen.at(-1)).toEqual(['shop-a', ['shop-a']]);
    let release;
    pendingFor['shop-b'] = new Promise((r) => { release = r; });
    seen.length = 0;
    await act(async () => { root.render(<Probe t="shop-b" />); });
    await flush();
    release();
    await flush();
    // Every render for shop B shows only shop B's rows or nothing.
    for (const [t, owners] of seen) expect(owners.every((o) => o === t)).toBe(true);
    expect(seen.at(-1)).toEqual(['shop-b', ['shop-b']]);
    await act(async () => { root.render(null); });
  });
});

describe('top-bar status pill', () => {
  const at = Date.UTC(2026, 10, 30, 4, 42);   // 10:12 am in the shop
  it('Updating, with the saved time', () => {
    const v = pillView({ state: 'updating', savedAt: at });
    expect(v).toMatchObject({ tone: 'updating', label: 'Updating', small: 'saved 10:12 am' });
    expect(renderToStaticMarkup(<StatusPill status={{ state: 'updating', savedAt: at }} />)).toContain('Updating');
  });
  it('Not up to date, with the saved time and Try again', () => {
    const v = pillView({ state: 'stale', savedAt: at, error: 'JWT expired' });
    expect(v).toMatchObject({ tone: 'stale', label: 'Not up to date', small: 'saved 10:12 am' });
    expect(v.title).toContain('JWT expired');
    const html = renderToStaticMarkup(<StatusPill status={{ state: 'stale', savedAt: at }} onRetry={() => {}} />);
    expect(html).toContain('Not up to date');
    expect(html).toContain('Try again');
  });
  it('Up to date, naming what arrived for a moment, then the plain dot', () => {
    expect(pillView({ state: 'ok', change: { key: 'client_payments', count: 1 } })).toMatchObject({ tone: 'ok', label: 'Up to date · 1 new payment' });
    expect(pillView({ state: 'ok', change: { key: 'sales:lean', count: 3 } }).label).toBe('Up to date · 3 new sales');
    expect(pillView({ state: 'ok', change: null })).toMatchObject({ tone: 'calm', label: 'Up to date' });
  });
});
