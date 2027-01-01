import { it, expect, vi, beforeEach } from 'vitest';

/**
 * An edit of a bill queued on the desktop and refused when it is sent (a
 * credit bill with payments on it, 20270315) comes back as not sent, with the
 * server's own words. The queue itself is unchanged.
 */
const box = { ops: [], bumpAttempts: vi.fn(), removeOp: vi.fn() };
const restRpc = vi.fn();
vi.mock('./supabase.js', () => ({ supabase: {}, restRpc: (...a) => restRpc(...a), restInsert: vi.fn(), restUpdate: vi.fn() }));
vi.mock('./offline/outbox.js', () => ({
  allOps: vi.fn(async () => box.ops), removeOp: (...a) => box.removeOp(...a), bumpAttempts: (...a) => box.bumpAttempts(...a),
  getActiveOwner: () => 'shop-a', activeShopId: () => 'shop-a', opBelongsTo: () => true,
}));
vi.mock('./offline/cache.js', () => ({ putRecords: vi.fn(), getMeta: vi.fn(), setMeta: vi.fn(), pruneCache: vi.fn(async () => ({ ran: false })) }));

const WORDS = '₹100.00 was already received on this credit bill. Keep it on Credit and record the rest with Collect payment. If that payment was a mistake, delete it first, then edit the bill.';

beforeEach(() => {
  vi.spyOn(console, 'warn').mockImplementation(() => {});
  vi.spyOn(console, 'error').mockImplementation(() => {});
  Object.defineProperty(globalThis, 'navigator', { value: { onLine: true }, configurable: true });
});

it('a refused queued edit is kept as not sent, with the server\'s words', async () => {
  restRpc.mockResolvedValue({ error: { code: 'P0001', message: WORDS, hint: 'PAYMENTS_ON_CREDIT_BILL' } });
  box.ops = [{ opId: 'op1', type: 'rpc', table: 'edit_sale', payload: { p_id: 'S1' }, attempts: 5 }];
  const { pushOutbox } = await import('./offline/syncEngine.js');
  expect((await pushOutbox()).sent).toBe(0);
  expect(restRpc).toHaveBeenCalledWith('edit_sale', { p_id: 'S1' });
  expect(box.removeOp).not.toHaveBeenCalled();
  expect(box.bumpAttempts).toHaveBeenCalledWith('op1', expect.objectContaining({ lastError: WORDS, status: 'FAILED' }));
});
