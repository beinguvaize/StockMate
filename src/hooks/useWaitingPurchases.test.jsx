import 'fake-indexeddb/auto';
import React, { act } from 'react';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { installMiniDom } from '../test/miniDom';
import { emptyDevice, rest } from '../test/calm';

/** The page stays open and nothing on it is read again: only the counts of the header change. */
const S = vi.hoisted(() => ({ counts: {} }));
vi.mock('../lib/supabase', () => ({ supabase: null, restRpc: vi.fn(), restInsert: vi.fn(), restUpdate: vi.fn() }));
vi.mock('../lib/offline/mode', async (real) => ({ ...(await real()), localFirstEnabled: () => true, outboxEnabled: () => true }));
vi.mock('../context/OfflineContext', () => ({ useOffline: () => S.counts }));

let dom; let root; let outbox;
beforeEach(async () => {
  dom = installMiniDom(); globalThis.IS_REACT_ACT_ENVIRONMENT = true; await emptyDevice();
  outbox = await import('../lib/offline/outbox'); outbox.setActiveOwner('A'); await outbox.clearOps();
});
afterEach(async () => { await act(async () => root.unmount()); await outbox.clearOps(); outbox.setActiveOwner(null); await rest(); dom.cleanup(); });

it('a purchase is refused for good while the page is open: no longer said to wait, and the page reads once; and again when it is sent after all', async () => {
  const { createRoot } = await import('react-dom/client');
  const { useWaitingPurchases } = await import('./useWaitingPurchases.js');
  const purchases = []; const suppliers = [{ id: 'S1', tenant_id: 'A', name: 'Supplier' }]; const refetch = vi.fn();
  let said; const Probe = () => { const w = useWaitingPurchases('A', { purchases, suppliers, refetch }); React.useEffect(() => { said = w; }); return null; };
  const show = async (counts, done = () => false) => {
    await act(async () => { S.counts = counts; root.render(<Probe />); });
    for (let i = 0; i < 100 && !done(); i += 1) await act(async () => { await new Promise((r) => { setTimeout(r, 20); }); });
  };
  root = createRoot(dom.container);
  await outbox.enqueue({ table: 'process_purchase', type: 'rpc', payload: { p_id: 'W1', p_tenant_id: 'A', p_supplier_id: 'S1', p_product_id: 'X1', p_quantity: 1, p_total_amount: 40, p_payment_type: 'CREDIT', p_date: '2026-12-22' } });
  await show({ pendingCount: 1, failedCount: 0 }, () => said.length);
  expect(said).toEqual([{ key: 'S1', name: 'Supplier', count: 1, due: 40 }]);

  await outbox.bumpAttempts((await outbox.allOps())[0].opId, { status: 'FAILED' });
  await show({ pendingCount: 1, failedCount: 1 }, () => refetch.mock.calls.length);
  expect(said).toEqual([]); expect(refetch).toHaveBeenCalledTimes(1);
  await show({ pendingCount: 1, failedCount: 1 });
  expect(refetch).toHaveBeenCalledTimes(1);
  await outbox.clearOps(); await show({ pendingCount: 0, failedCount: 0 }, () => refetch.mock.calls.length > 1);
  expect(refetch).toHaveBeenCalledTimes(2); expect(said).toEqual([]);
}, 20000);
