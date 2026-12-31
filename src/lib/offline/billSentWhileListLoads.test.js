import 'fake-indexeddb/auto';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { installMiniDom } from '../../test/miniDom.js';

// A bill rung up and sent while the list it belongs to is still being read.
// The server worked its answer out before the bill arrived, and by the time
// the answer lands the bill has left the queue: neither names it. Real store,
// device copy and queue; only the server's answers are played.
const T = '3d666d92-f5b4-44c3-a811-270557ad2fc6';
const row = (id, h) => ({ id, tenant_id: T, created_at: `2026-12-10T0${h}:00:00Z`, updated_at: `2026-12-10T0${h}:00:00Z`, deleted_at: null, items: [], shopId: null, totalAmount: 50 });
const OLD = [row('S2', 2), row('S1', 1)];
let M; let answers; let store; let shown;
// The server's answer, and the list once it is on screen.
const answer = async (rows) => {
  const before = shown;
  await vi.waitFor(() => expect(answers.sales).toBeTruthy());
  answers.sales(rows); answers.sales = null;
  await vi.waitFor(() => expect(shown).toBe(before + 1));
};

beforeEach(async () => {
  installMiniDom();
  Object.defineProperty(globalThis, 'navigator', { value: { userAgent: 'Electron/30', onLine: true, language: 'en' }, configurable: true, writable: true });
  vi.spyOn(console, 'warn').mockImplementation(() => {}); vi.spyOn(console, 'error').mockImplementation(() => {});
  vi.resetModules();
  M = { outbox: await import('./outbox.js'), cache: await import('./cache.js'), hook: await import('./hookAdapter.js'), store: await import('../salesStore.js') };
  M.outbox.setActiveOwner(T); await M.outbox.clearOps();
  await M.cache.putRecords('sales', OLD);
  answers = {}; shown = 0;
  store = M.store.createSalesStore({
    client: {}, tenantId: T, electron: true, today: () => '2026-12-10',
    readCacheThenRevalidate: (table, _q, onRefresh) => M.hook.readCacheThenRevalidate(
      table, () => new Promise((ok) => { answers[table] = (data) => ok({ data, error: null }); }), (rows) => { onRefresh(rows); if (table === 'sales') shown += 1; }),
  });
  store.subscribe(() => {});
});
afterEach(async () => { for (const id of ['S1', 'S2', 'S3']) await M.cache.removeRecord('sales', id); vi.restoreAllMocks(); });

const ring = async () => {
  await M.outbox.enqueueAll([{ table: 'process_sale', type: 'rpc', payload: { p_id: 'S3', p_tenant_id: T } }]);
  await M.cache.putRecords('sales', [row('S3', 3)]);
  store.patchLocal('sales', [row('S3', 3)]);
};
const sent = async () => { for (const op of await M.outbox.allOps()) await M.outbox.removeOp(op.opId); };
const ids = () => store.state.sales.map((r) => r.id);

describe('a bill sent while the list is still loading', () => {
  it('stays on the list when the answer does not have it yet', async () => {
    await store.loadAll();
    await ring(); await sent();
    await answer(OLD);
    expect(ids()).toEqual(['S3', 'S2', 'S1']);
    expect(await M.outbox.allOps()).toEqual([]);
  });
  it('still waiting: as before, once', async () => {
    await store.loadAll();
    await ring();
    await answer(OLD);
    expect(ids()).toEqual(['S3', 'S2', 'S1']);
  });
  it('a later full read decides again', async () => {
    await store.loadAll();
    await ring(); await sent();
    await answer(OLD);
    await store.loadAll();
    await answer(OLD);
    expect(ids()).toEqual(['S2', 'S1']);
  });
});
