import { describe, it, expect, vi, beforeEach } from 'vitest';

/**
 * A queued change the server refuses keeps the server's reason AND its
 * support code (errorCodes.js), so Sync Diagnostics can show
 * "SYNC-03 · DB-02 · Only the shop owner can delete an estimate." instead of
 * a silent drop. Example: a staff member's estimate delete queued offline on
 * the desktop, refused by 20270151 when it is sent.
 */
const outbox = {
  ops: [],
  bumpAttempts: vi.fn(),
  removeOp: vi.fn(),
};
const restUpdate = vi.fn();
vi.mock('../supabase.js', () => ({ supabase: {}, restRpc: vi.fn(), restInsert: vi.fn(), restUpdate: (...a) => restUpdate(...a) }));
vi.mock('./outbox.js', () => ({
  allOps: vi.fn(async () => outbox.ops),
  removeOp: (...a) => outbox.removeOp(...a),
  bumpAttempts: (...a) => outbox.bumpAttempts(...a),
  getActiveOwner: () => 'shop-a', activeShopId: () => 'shop-a', opBelongsTo: () => true,
}));
vi.mock('./cache.js', () => ({ putRecords: vi.fn(), getMeta: vi.fn(), setMeta: vi.fn(), pruneCache: vi.fn(async () => ({ ran: false })) }));

describe('pushOutbox: a refused delete is kept with its reason and support code', () => {
  beforeEach(() => {
    outbox.bumpAttempts.mockReset(); outbox.removeOp.mockReset(); restUpdate.mockReset();
    vi.spyOn(console, 'warn').mockImplementation(() => {});
    vi.spyOn(console, 'error').mockImplementation(() => {});
    // a browser that is online (Node has no navigator.onLine, which the
    // engine would read as offline and keep the op as a network failure)
    // (Node 20, as CI runs, has no global navigator at all: replace it whole,
    // as writeOutcome.test.js does.)
    Object.defineProperty(globalThis, 'navigator', { value: { onLine: true }, configurable: true });
  });

  it('owner-only refusal (42501) -> DB-02, not removed', async () => {
    outbox.ops = [{ opId: 'op1', type: 'delete', table: 'estimates', payload: { id: 'E1' }, attempts: 0 }];
    restUpdate.mockResolvedValue({ error: { code: '42501', message: 'Only the shop owner can delete an estimate. You can still edit it.', hint: 'OWNER_ONLY_DELETE' } });
    const { pushOutbox } = await import('./syncEngine.js');
    const res = await pushOutbox();
    expect(res.sent).toBe(0);
    expect(outbox.removeOp).not.toHaveBeenCalled();
    expect(outbox.bumpAttempts).toHaveBeenCalledWith('op1', expect.objectContaining({
      lastError: 'Only the shop owner can delete an estimate. You can still edit it.',
      lastCode: 'DB-02',
      status: 'PENDING',
    }));
  });

  it('a queued soft delete of a loan with payments: the server sentence is kept, word for word', async () => {
    // Desktop offline: removeAccount queues { type: 'delete', table: 'accounts' }
    // (sent as UPDATE deleted_at). trg_loan_delete_guard (20270220) refuses it.
    // Sync Diagnostics shows "SYNC-03 · DB-02 · " + this sentence.
    outbox.ops = [{ opId: 'op3', type: 'delete', table: 'accounts', payload: { id: 'LN1' }, attempts: 0 }];
    restUpdate.mockResolvedValue({ error: { code: '42501', message: 'This loan has payments. Undo them first, or keep the loan.', hint: 'LOAN_HAS_PAYMENTS' } });
    const { pushOutbox } = await import('./syncEngine.js');
    const res = await pushOutbox();
    expect(res.sent).toBe(0);
    expect(outbox.removeOp).not.toHaveBeenCalled();
    expect(restUpdate).toHaveBeenCalledWith('accounts', expect.objectContaining({ deleted_at: expect.any(String) }), { id: 'LN1' });
    expect(outbox.bumpAttempts).toHaveBeenCalledWith('op3', expect.objectContaining({
      lastError: 'This loan has payments. Undo them first, or keep the loan.',
      lastCode: 'DB-02',
      status: 'PENDING',
    }));
  });

  it('after the attempt ceiling it is FAILED (the red "not sent" count), code kept', async () => {
    outbox.ops = [{ opId: 'op2', type: 'delete', table: 'price_lists', payload: { id: 'P1' }, attempts: 5 }];
    restUpdate.mockResolvedValue({ error: { code: '42501', message: 'Only the shop owner can delete a price from a price list. You can still edit it.' } });
    const { pushOutbox } = await import('./syncEngine.js');
    await pushOutbox();
    expect(outbox.bumpAttempts).toHaveBeenCalledWith('op2', expect.objectContaining({ lastCode: 'DB-02', status: 'FAILED' }));
  });
});
