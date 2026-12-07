import { describe, it, expect, vi } from 'vitest';

/**
 * onSyncCycle: a screen waiting on a queued write (the client account's
 * "Deleting…" receipt) is told when a sync cycle has finished, so it reads
 * the outbox again and re-reads its list. It adds no request of its own.
 */
vi.mock('../supabase.js', () => ({ supabase: null, restRpc: vi.fn(), restInsert: vi.fn(), restUpdate: vi.fn() }));
vi.mock('./outbox.js', () => ({
  allOps: vi.fn(async () => []), removeOp: vi.fn(), bumpAttempts: vi.fn(),
  getActiveOwner: () => 'shop-a', activeShopId: () => 'shop-a', opBelongsTo: () => true,
}));
vi.mock('./cache.js', () => ({ putRecords: vi.fn(), getMeta: vi.fn(), setMeta: vi.fn(), pruneCache: vi.fn(async () => ({ ran: false })) }));

describe('onSyncCycle', () => {
  it('tells listeners after each cycle, and stops after unsubscribe', async () => {
    const eng = await import('./syncEngine.js');
    const fn = vi.fn();
    const off = eng.onSyncCycle(fn);
    await eng.syncNow();
    expect(fn).toHaveBeenCalledTimes(1);
    off();
    await eng.syncNow();
    expect(fn).toHaveBeenCalledTimes(1);
  });

  it('a listener that throws does not break the cycle', async () => {
    const eng = await import('./syncEngine.js');
    const off = eng.onSyncCycle(() => { throw new Error('boom'); });
    const spy = vi.spyOn(console, 'error').mockImplementation(() => {});
    await expect(eng.syncNow()).resolves.toBeTruthy();
    off();
    spy.mockRestore();
  });
});
