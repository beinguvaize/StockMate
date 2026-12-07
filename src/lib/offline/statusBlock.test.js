import { describe, it, expect, vi } from 'vitest';
import {
  BLOCKED_STATUSES, blockedStatus, blockedMessage, safeToSignOutNow,
  leaveSignOutReason, takeSignOutReason, actOnBlockedStatus,
} from './statusBlock.js';
import { isSubscriptionActive } from './authGuard.js';

const memStore = () => {
  const m = new Map();
  return { getItem: (k) => (m.has(k) ? m.get(k) : null), setItem: (k, v) => m.set(k, String(v)), removeItem: (k) => m.delete(k) };
};

const env = (over = {}) => {
  const calls = [];
  return {
    calls,
    path: () => '/dashboard',
    modalOpen: () => false,
    sendWaiting: vi.fn(async () => { calls.push('send'); }),
    leaveReason: vi.fn((m) => { calls.push(`reason:${m}`); }),
    signOut: vi.fn(async () => { calls.push('signout'); }),
    ...over,
  };
};

describe('blocked statuses', () => {
  it('one list for the sign-in check and the offline guard', () => {
    expect(BLOCKED_STATUSES).toEqual(['SUSPENDED', 'CANCELLED', 'EXPIRED']);
    for (const s of BLOCKED_STATUSES) expect(isSubscriptionActive({ subscription: { status: s } })).toBe(false);
    for (const s of ['ACTIVE', 'TRIAL', 'PAST_DUE']) expect(isSubscriptionActive({ subscription: { status: s } })).toBe(true);
  });
  it('reads any spelling, ignores the rest', () => {
    expect(blockedStatus(' suspended ')).toBe('SUSPENDED');
    expect(blockedStatus('ACTIVE')).toBe(null);
    expect(blockedStatus(null)).toBe(null);
  });
  it('same words as a refused sign-in', () => {
    expect(blockedMessage('SUSPENDED')).toBe('Account suspended. Contact support to reactivate.');
  });
});

describe('safe moment', () => {
  it('waits on billing screens and while a dialog is open', () => {
    expect(safeToSignOutNow({ path: '/sales' })).toBe(false);
    expect(safeToSignOutNow({ path: '/vehicles/van-sale' })).toBe(false);
    expect(safeToSignOutNow({ path: '/dashboard', modalOpen: true })).toBe(false);
    expect(safeToSignOutNow({ path: '/sales/history' })).toBe(true);
    expect(safeToSignOutNow({ path: '/dashboard' })).toBe(true);
  });
});

describe('status flip while online', () => {
  it('in the middle of a bill: nothing happens until the bill is done', async () => {
    let path = '/sales';
    const e = env({ path: () => path });
    expect(await actOnBlockedStatus('SUSPENDED', e)).toBe('waiting');
    expect(e.sendWaiting).not.toHaveBeenCalled();
    expect(e.signOut).not.toHaveBeenCalled();
    path = '/dashboard';
    expect(await actOnBlockedStatus('SUSPENDED', e)).toBe('signed-out');
  });
  it('sends waiting bills first, then leaves the reason, then signs out', async () => {
    const e = env();
    await actOnBlockedStatus('EXPIRED', e);
    expect(e.calls).toEqual(['send', 'reason:Account expired. Contact support to reactivate.', 'signout']);
  });
  it('a failed send still signs out (unsent bills stay on this computer)', async () => {
    const e = env({ sendWaiting: vi.fn(async () => { throw new Error('offline'); }) });
    const warn = vi.spyOn(console, 'warn').mockImplementation(() => {});
    expect(await actOnBlockedStatus('CANCELLED', e)).toBe('signed-out');
    expect(e.signOut).toHaveBeenCalled();
    warn.mockRestore();
  });
});

describe('sign-out reason', () => {
  it('is read once', () => {
    const store = memStore();
    leaveSignOutReason('Account suspended. Contact support to reactivate.', store);
    expect(takeSignOutReason(store)).toBe('Account suspended. Contact support to reactivate.');
    expect(takeSignOutReason(store)).toBe('');
  });
  it('survives storage that throws', () => {
    const bad = { getItem: () => { throw new Error('x'); }, setItem: () => { throw new Error('x'); } };
    expect(() => leaveSignOutReason('m', bad)).not.toThrow();
    expect(takeSignOutReason(bad)).toBe('');
  });
});
