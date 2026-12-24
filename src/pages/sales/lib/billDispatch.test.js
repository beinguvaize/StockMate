import { describe, it, expect, vi } from 'vitest';
import {
  isBillVoided, canDispatch, isPendingDispatch, returnHeldReason,
  RETURN_BEFORE_DISPATCH_WHY, DISPATCH_UNCONFIRMED, dispatchFailureMessage, runDispatch,
} from './billDispatch';
import { refundFailure } from '../../../lib/clientRefund';

/**
 * Sales history: Dispatch and Return on a Delivery bill, kept in step with
 * dispatch_sale (20270192) and process_sales_return (20270193).
 */

const pending = { id: 'SAL-D1', fulfillment_status: 'PENDING_DISPATCH', paymentStatus: 'PAID', items: [{ productId: 'P1', quantity: 2 }] };
const dispatched = { ...pending, fulfillment_status: 'DISPATCHED' };
const pickup = { ...pending, fulfillment_status: null };

describe('which actions a Delivery bill offers', () => {
  it('a bill waiting for dispatch: Mark as dispatched, no Return, with the reason', () => {
    expect(canDispatch(pending)).toBe(true);
    expect(isPendingDispatch(pending)).toBe(true);
    expect(returnHeldReason(pending)).toBe(RETURN_BEFORE_DISPATCH_WHY);
    expect(RETURN_BEFORE_DISPATCH_WHY).toBe('Not dispatched yet. Dispatch it first, then a return can be made.');
  });

  it('a dispatched or pickup bill: no Dispatch, Return not held', () => {
    for (const s of [dispatched, pickup]) {
      expect(canDispatch(s)).toBe(false);
      expect(returnHeldReason(s)).toBe('');
    }
  });

  it('a voided bill is never offered Mark as dispatched (every way it is marked)', () => {
    const voids = [
      { ...pending, paymentStatus: 'VOIDED' },
      { ...pending, paymentStatus: 'FAILED' },
      { ...pending, paymentStatus: undefined, status: 'cancelled' },
      { ...pending, voided_at: '2026-12-14T10:00:00Z' },
      { ...pending, deleted_at: '2026-12-14T10:00:00Z' },
    ];
    for (const s of voids) {
      expect(isBillVoided(s)).toBe(true);
      expect(canDispatch(s)).toBe(false);
      // No "dispatch it first" line either: it cannot be dispatched.
      expect(returnHeldReason(s)).toBe('');
    }
    expect(isBillVoided(pending)).toBe(false);
    expect(isBillVoided(null)).toBe(false);
  });
});

describe('what the screen says when dispatch fails', () => {
  it('a refusal is the server\'s own sentence', () => {
    const err = { message: 'This bill is voided, so it cannot be dispatched.', hint: 'BILL_IS_VOIDED', code: '23514' };
    expect(dispatchFailureMessage(err)).toBe('Not dispatched. This bill is voided, so it cannot be dispatched.');
  });

  it('a dropped connection never says "Not dispatched"', () => {
    const msg = dispatchFailureMessage(new TypeError('Failed to fetch'));
    expect(msg.startsWith(DISPATCH_UNCONFIRMED)).toBe(true);
    expect(msg).toContain('may have gone through');
    expect(msg).toContain('(Failed to fetch)');
    expect(msg).not.toMatch(/not dispatched|not saved/i);
  });
});

describe('pressing Mark as dispatched', () => {
  const quiet = () => vi.spyOn(console, 'error').mockImplementation(() => {});

  it('success: no message, no re-read', async () => {
    const notify = vi.fn(); const reread = vi.fn();
    const res = await runDispatch('SAL-D1', { dispatchSale: vi.fn().mockResolvedValue({ success: true }), notify, reread });
    expect(res).toEqual({ success: true });
    expect(notify).not.toHaveBeenCalled();
    expect(reread).not.toHaveBeenCalled();
  });

  it('refused: logs the real error, shows the reason, no re-read', async () => {
    const log = quiet();
    const notify = vi.fn(); const reread = vi.fn();
    const error = { message: 'This bill is voided, so it cannot be dispatched.', hint: 'BILL_IS_VOIDED' };
    const dispatchSale = vi.fn().mockResolvedValue({ error });
    await runDispatch('SAL-D1', { dispatchSale, notify, reread });
    expect(dispatchSale).toHaveBeenCalledWith('SAL-D1');
    expect(log).toHaveBeenCalledWith('[sales] dispatch_sale failed', error);
    expect(notify).toHaveBeenCalledWith('Not dispatched. This bill is voided, so it cannot be dispatched.', 'error', 10000);
    expect(reread).not.toHaveBeenCalled();
    log.mockRestore();
  });

  it('connection dropped (or thrown): says it may have gone through and reads the list again', async () => {
    const log = quiet();
    for (const dispatchSale of [
      vi.fn().mockResolvedValue({ error: new TypeError('Failed to fetch') }),
      vi.fn().mockRejectedValue(new Error('Request timed out. Check your connection.')),
    ]) {
      const notify = vi.fn(); const reread = vi.fn().mockResolvedValue();
      const res = await runDispatch('SAL-D1', { dispatchSale, notify, reread });
      expect(res.error).toBeTruthy();
      expect(notify.mock.calls[0][0].startsWith(DISPATCH_UNCONFIRMED)).toBe(true);
      expect(reread).toHaveBeenCalledOnce();
    }
    log.mockRestore();
  });

  it('a failed re-read is logged, not thrown', async () => {
    const log = quiet();
    const reread = vi.fn().mockRejectedValue(new Error('Failed to fetch'));
    await expect(runDispatch('SAL-D1', {
      dispatchSale: vi.fn().mockResolvedValue({ error: new TypeError('Failed to fetch') }), notify: vi.fn(), reread,
    })).resolves.toBeTruthy();
    expect(log).toHaveBeenCalledWith('[sales] re-read after dispatch failed', expect.any(Error));
    log.mockRestore();
  });
});

describe('a return on a stale screen (bill not yet dispatched)', () => {
  it('the refusal passes through in the server\'s words', () => {
    const err = { message: 'This bill has not been dispatched yet. Dispatch it or edit the bill instead.', hint: 'RETURN_BEFORE_DISPATCH', code: '23514' };
    const f = refundFailure(err);
    expect(f.kind).toBe('refused');
    expect(f.hint).toBe('RETURN_BEFORE_DISPATCH');
    expect(f.message).toBe('This bill has not been dispatched yet. Dispatch it or edit the bill instead.');
  });
});
