import 'fake-indexeddb/auto';
import React, { act } from 'react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { installMiniDom } from '../test/miniDom';

/**
 * A duplicate that waits in this computer's queue gets a bill of its own when it is
 * sent. The real hook, queue and sending; the server puts a purchase without a bill
 * number on a bill without one of the same supplier, as process_purchase does.
 */
const server = vi.hoisted(() => ({ online: false, desktop: false, rows: new Map(), calls: [], refuse: false }));
vi.mock('../lib/offline/hookAdapter', async (real) => ({
  ...(await real()),
  isElectron: () => server.desktop,
  fetchWithCache: async () => ({ data: [] }),
  readCacheThenRevalidate: async () => [],
  upsertCachedRow: async () => {},
}));
vi.mock('../lib/offline/mode', async (real) => ({ ...(await real()), localFirstEnabled: () => true, outboxEnabled: () => true }));
const chain = new Proxy(() => chain, { get: (_t, k) => (k === 'then' ? (ok) => Promise.resolve({ data: [], error: null }).then(ok) : chain) });
vi.mock('../lib/supabase', () => ({
  supabase: chain, restInsert: vi.fn(),
  restRpc: async (name, p) => {
    if (!server.online) return { data: null, error: new TypeError('Failed to fetch') };
    server.calls.push(`${name} ${p.p_id}`);
    if (server.refuse) return { data: null, error: { code: 'P0001', message: 'month closed' } };
    const other = [...server.rows.values()].find((r) => r.supplier === p.p_supplier_id && !r.bill_no && !p.p_bill_no);
    if (!server.rows.has(p.p_id)) server.rows.set(p.p_id, { id: p.p_id, supplier: p.p_supplier_id, bill_no: p.p_bill_no, bill_id: other?.bill_id || p.p_id, total: p.p_total_amount });
    return { data: null, error: null };
  },
  restUpdate: async (table, values, match) => {
    server.calls.push(`${table} ${match.id} ${JSON.stringify(values)}`);
    const row = server.rows.get(match.id);
    if (row) Object.assign(row, values);
    return { data: null, error: null };
  },
}));
vi.mock('../context/AuthContext', () => ({ useAuth: () => ({ currentUser: { id: 'u1' } }) }));
vi.mock('../lib/realtime', () => ({ realtimeEnabled: () => false }));
vi.mock('./useRefetchOnFocus', () => ({ default: () => {} }));
vi.mock('./useFreshness', () => ({ useFreshness: () => ({}), useReadOwner: () => null, focusRefresh: () => {} }));

let dom; let root; let hook; let outbox; let engine;
const settle = (fn) => act(async () => { await fn?.(); await new Promise((r) => { setTimeout(r, 5); }); });
beforeEach(async () => {
  dom = installMiniDom(); globalThis.IS_REACT_ACT_ENVIRONMENT = true;
  Object.assign(server, { online: false, desktop: false, rows: new Map([['P1', { id: 'P1', supplier: 'S1', bill_no: null, bill_id: 'P1', total: 50 }]]), calls: [], refuse: false });
  vi.spyOn(console, 'warn').mockImplementation(() => {}); vi.spyOn(console, 'error').mockImplementation(() => {});
  outbox = await import('../lib/offline/outbox'); engine = await import('../lib/offline/syncEngine');
  outbox.setActiveOwner('A'); await outbox.clearOps();
});
afterEach(async () => { await act(async () => root?.unmount()); dom.cleanup(); vi.restoreAllMocks(); });
const open = async (desktop) => {
  server.desktop = desktop;
  const { createRoot } = await import('react-dom/client');
  const { usePurchases } = await import('./usePurchases.js');
  const Probe = () => { const h = usePurchases('A'); React.useEffect(() => { hook = h; }); return null; };
  root = createRoot(dom.container);
  await settle(() => root.render(<Probe />));
};
const line = (id, more) => ({
  id, linked_product_id: 'X1', quantity: 1, total_amount: 50, supplier_id: 'S1', supplier_name: 'Supplier One',
  payment_type: 'CREDIT', date: '2026-07-17', notes: 'n', userId: 'u1', ...more,
});
const send = async () => { server.online = true; await engine.pushOutbox(); };

describe.each([['desktop', true], ['web, the connection lost', false]])('%s', (_n, desktop) => {
  it('a duplicate that waited stands on a bill of its own once it is sent', async () => {
    await open(desktop);
    let res; await settle(async () => { res = await hook.add(line('P2', { ownBill: true })); });
    expect(res).toMatchObject({ success: true, queued: true });
    await send();
    expect(server.rows.get('P2')).toMatchObject({ bill_id: 'P2', total: 50 });
    expect(server.rows.get('P1').bill_id).toBe('P1');
    expect(await outbox.allOps()).toEqual([]);
  });

  it('only its bill is written, after the purchase itself', async () => {
    await open(desktop);
    await settle(() => hook.add(line('P2', { ownBill: true })));
    await send();
    expect(server.calls).toEqual(['process_purchase P2', 'purchases P2 {"id":"P2","bill_id":"P2"}']);
  });

  it('any other purchase that waited is sent as before: one request, and the server says which bill', async () => {
    await open(desktop);
    await settle(() => hook.add(line('P2')));
    expect((await outbox.allOps()).map((o) => [o.table, o.type])).toEqual([['process_purchase', 'rpc']]);
    await send();
    expect(server.calls).toEqual(['process_purchase P2']);
    expect(server.rows.get('P2').bill_id).toBe('P1');
  });

  it('refused by the server: it stays waiting, and nothing is booked', async () => {
    await open(desktop);
    await settle(() => hook.add(line('P2', { ownBill: true })));
    server.refuse = true; await send();
    expect(server.rows.has('P2')).toBe(false);
    expect((await outbox.allOps()).map((o) => o.table)).toContain('process_purchase');
  });
});

it('saved at once in the browser: nothing is put in the queue', async () => {
  await open(false); server.online = true;
  await settle(() => hook.add(line('P2', { ownBill: true })));
  expect(server.calls).toEqual(['process_purchase P2']);
  expect(await outbox.allOps()).toEqual([]);
});

/** The row in the list while a purchase waits: paid as the server will book it, so nothing shows as due that is not. */
describe.each([['desktop', true], ['web, the connection lost', false]])('what a waiting purchase shows as paid, %s', (_n, desktop) => {
  it.each([
    ['cash, nothing said about the money', { payment_type: 'CASH' }, 50],
    ['UPI', { payment_type: 'UPI' }, 50],
    ['credit', { payment_type: 'CREDIT' }, 0],
    ['credit, part paid', { payment_type: 'CREDIT', paid_amount: 20 }, 20],
  ])('%s', async (_what, more, paid) => {
    await open(desktop);
    await settle(() => hook.add(line('P2', more)));
    expect(hook.purchases.find((r) => r.id === 'P2')).toMatchObject({ total_amount: 50, paid_amount: paid });
    const [{ payload }] = await outbox.allOps();
    expect(payload.p_paid_amount).toBe(more.paid_amount ?? null);   // what is sent: as before
  });
});
