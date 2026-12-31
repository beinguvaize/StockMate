import React from 'react';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { installMiniDom } from '../test/miniDom.js';

/**
 * A van sale on the web is dated by the shop's day (Asia/Kolkata), like every
 * other sale. The UTC day is the day before until 05:30.
 */
const calls = [];
const chain = new Proxy(() => chain, { get: (_t, k) => (k === 'then' ? (ok) => Promise.resolve({ data: [], error: null }).then(ok) : chain) });
vi.mock('../lib/supabase', () => ({
  supabase: chain, restInsert: vi.fn(), restUpdate: vi.fn(),
  restRpc: async (fn, params) => { calls.push([fn, params]); return { data: null, error: null }; },
}));
vi.mock('../lib/offline/hookAdapter', () => ({
  isElectron: () => false, fetchWithCache: async () => ({ data: [] }), readFromServer: async () => [],
}));
vi.mock('../context/OfflineContext', () => ({ useOffline: () => ({ online: true }) }));
vi.mock('../context/AuthContext', () => ({ useAuth: () => ({ currentUser: { id: 'u1' } }) }));
vi.mock('../lib/realtime', () => ({ realtimeEnabled: () => false }));
vi.mock('./useRefetchOnFocus', () => ({ default: () => {} }));

globalThis.React = React;
const { useOperations } = await import('./useOperations.js');

let dom; let root; let act;
beforeEach(async () => {
  calls.length = 0;
  dom = installMiniDom();
  ({ act } = await import('react'));
  const { createRoot } = await import('react-dom/client');
  root = createRoot(dom.container);
});
afterEach(async () => { await act(async () => root.unmount()); dom.cleanup(); vi.useRealTimers(); });

const sellAt = async (iso) => {
  vi.useFakeTimers({ toFake: ['Date'], now: new Date(iso) });
  let ops;
  const Probe = () => { ops = useOperations('t1'); return null; };
  await act(async () => { root.render(<Probe />); });
  let res;
  await act(async () => {
    res = await ops.recordVanSale('R1', 'VAN-1', {
      clientId: 'c1', paymentMethod: 'CASH', totalAmount: 20,
      items: [{ productId: 'p1', productName: 'Rice', quantity: 2, sellingPrice: 10 }],
    });
  });
  expect(res).toEqual({ success: true, error: null });
  expect(calls.map(([fn]) => fn)).toEqual(['process_sale']);
  return calls[0][1];
};

describe('the day on a web van sale', () => {
  it('02:00 in India: that day, not the day before; nothing else changes', async () => {
    const params = await sellAt('2026-12-10T02:00:00+05:30');
    expect(params.p_date).toBe('2026-12-10');
    expect(params).toMatchObject({
      p_shop_id: 'c1', p_total_amount: 20, p_payment_method: 'CASH', p_payment_status: 'PAID',
      p_location_id: 'VAN-1', p_route_id: 'R1', p_tenant_id: 't1', p_user_id: 'u1', p_source_app: 'WEB',
    });
  });

  it('23:30 in India is still that day', async () => {
    expect((await sellAt('2026-12-10T23:30:00+05:30')).p_date).toBe('2026-12-10');
  });
});
