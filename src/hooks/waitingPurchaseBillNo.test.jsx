import React, { act } from 'react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { installMiniDom } from '../test/miniDom';
import { groupPurchasesIntoBills } from '../lib/bills';

/**
 * A purchase waiting on this device shows its supplier's bill number, so two
 * numbered bills are two bills on the list before they are sent. What is sent
 * is written out in full here: showing the number changes none of it.
 */
const state = vi.hoisted(() => ({ desktop: true, queued: [], sent: [], kept: [] }));
vi.mock('../lib/offline/hookAdapter', () => ({
  isElectron: () => state.desktop,
  isOfflineError: () => true,
  fetchWithCache: async () => ({ data: [] }),
  readCacheThenRevalidate: async () => [],
  queueFirst: async (op) => { state.queued.push(structuredClone(op)); return { queued: true, stop: null }; },
  queueAfterTransportFailure: async (op) => { state.queued.push(structuredClone(op)); return true; },
  upsertCachedRow: async (table, row) => { state.kept.push([table, structuredClone(row)]); },
}));
const chain = new Proxy(() => chain, { get: (_t, k) => (k === 'then' ? (ok) => Promise.resolve({ data: [], error: null }).then(ok) : chain) });
vi.mock('../lib/supabase', () => ({
  supabase: chain, restInsert: vi.fn(), restUpdate: vi.fn(),
  restRpc: async (name, params) => { state.sent.push([name, structuredClone(params)]); return { data: null, error: new TypeError('Failed to fetch') }; },
}));
vi.mock('../context/AuthContext', () => ({ useAuth: () => ({ currentUser: { id: 'u1' } }) }));
vi.mock('../lib/realtime', () => ({ realtimeEnabled: () => false }));
vi.mock('./useRefetchOnFocus', () => ({ default: () => {} }));
vi.mock('./useFreshness', () => ({ useFreshness: () => ({}), useReadOwner: () => null, focusRefresh: () => {} }));

let dom; let root; let hook;
const settle = (fn) => act(async () => { await fn?.(); await new Promise((r) => { setTimeout(r, 5); }); });
beforeEach(() => {
  dom = installMiniDom(); globalThis.IS_REACT_ACT_ENVIRONMENT = true;
  Object.assign(state, { queued: [], sent: [], kept: [] });
});
afterEach(async () => { await act(async () => root.unmount()); dom.cleanup(); });
const open = async (desktop) => {
  state.desktop = desktop;
  const { createRoot } = await import('react-dom/client');
  const { usePurchases } = await import('./usePurchases.js');
  const Probe = () => { const h = usePurchases('A'); React.useEffect(() => { hook = h; }); return null; };
  root = createRoot(dom.container);
  await settle(() => root.render(<Probe />));
};
const line = (id, bill_no) => ({
  id, bill_no, linked_product_id: 'P1', quantity: 2, total_amount: 50, supplier_id: 'S1', supplier_name: 'Supplier One',
  payment_type: 'CREDIT', paid_amount: 10, date: '2026-07-17', notes: 'n', userId: 'u1',
});
const request = (id, bill_no) => ({
  p_id: id, p_product_id: 'P1', p_quantity: 2, p_total_amount: 50, p_supplier_id: 'S1', p_payment_type: 'CREDIT',
  p_date: '2026-07-17', p_notes: 'n', p_user_id: 'u1', p_location_id: null, p_tenant_id: 'A', p_bill_no: bill_no, p_paid_amount: 10,
});

describe.each([['desktop', true], ['web, the connection lost', false]])('%s', (_n, desktop) => {
  it('two numbered bills waiting are two bills on the list, each with its number', async () => {
    await open(desktop);
    await settle(() => hook.add(line('PUR-1', 'INV-1')));
    await settle(() => hook.add(line('PUR-2', 'INV-2')));
    expect(groupPurchasesIntoBills(hook.purchases).map((b) => b.bill_no).sort()).toEqual(['INV-1', 'INV-2']);
    // The copy kept on the device shows the same after a reload.
    expect(state.kept.map(([t, r]) => [t, r.id, r.bill_no])).toEqual([['purchases', 'PUR-1', 'INV-1'], ['purchases', 'PUR-2', 'INV-2']]);
  });

  it('a waiting bill with no number has none', async () => {
    await open(desktop);
    await settle(() => hook.add(line('PUR-1', '')));
    expect(state.kept[0][1].bill_no).toBeNull();
  });

  it('what is sent is the same request as before, field for field', async () => {
    await open(desktop);
    await settle(() => hook.add(line('PUR-1', ' inv-1 ')));
    await settle(() => hook.add(line('PUR-2', '')));
    const want = [request('PUR-1', ' inv-1 '), request('PUR-2', null)];
    expect(state.queued).toEqual(want.map((payload) => ({ table: 'process_purchase', type: 'rpc', payload })));
    expect(state.sent).toEqual(desktop ? [] : want.map((p) => ['process_purchase', p]));
  });
});
