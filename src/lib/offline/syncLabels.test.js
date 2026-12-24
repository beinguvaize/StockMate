import { describe, it, expect } from 'vitest';
import { failedLabel, waitingToSend, syncControlView, syncedAgo } from './syncLabels.js';
import { summariseOps } from './outbox.js';
import { graceNearlyUp, GRACE_WARN_DAYS } from './useOfflineGrace.js';

const base = { online: true, syncing: false, pendingCount: 0, failedCount: 0, failedBills: 0, graceNear: null };
const view = (over) => syncControlView({ ...base, ...over });

describe('failedLabel', () => {
  it('names bills first, then other changes, nothing when none', () => {
    expect(failedLabel(2, 2)).toBe('2 bills not sent');
    expect(failedLabel(1, 0)).toBe('1 change not sent');
    expect(failedLabel(0, 0)).toBe(null);
  });
});

describe('waiting to send leaves the refused ones out', () => {
  it('is pending minus refused, never below zero', () => {
    expect(waitingToSend(5, 2)).toBe(3);
    expect(waitingToSend(2, 2)).toBe(0);
    expect(waitingToSend(1, 3)).toBe(0);          // stale count after a fallback read
    expect(waitingToSend(undefined, undefined)).toBe(0);
  });

  it('matches the outbox: pendingCount (mine) includes the refused (mineFailed)', () => {
    const owner = 'shop-a';
    const ops = [
      { status: 'PENDING', tenantId: owner, table: 'sales' },
      { status: 'PENDING', tenantId: owner, table: 'expenses' },
      { status: 'FAILED', tenantId: owner, table: 'sales' },
    ];
    const sum = summariseOps(ops, owner);
    // The precondition the subtraction rests on: refused ops are inside `mine`.
    expect(sum.mine).toBeGreaterThanOrEqual(sum.mineFailed);
    expect(waitingToSend(sum.mine, sum.mineFailed)).toBe(sum.mine - sum.mineFailed);
  });
});

describe('the one control: label and colour per state', () => {
  it('Synced is quiet (green dot, no fill)', () => {
    expect(view({})).toMatchObject({ tone: 'quiet', label: 'Synced', waiting: 0, notSent: null });
  });
  it('Syncing is amber', () => {
    expect(view({ syncing: true })).toMatchObject({ tone: 'busy', label: 'Syncing' });
  });
  it('N to send is amber and counts only what is waiting', () => {
    expect(view({ pendingCount: 3 })).toMatchObject({ tone: 'wait', label: '3 to send', waiting: 3 });
    expect(view({ pendingCount: 140 }).label).toBe('99+ to send');
  });
  it('Offline with no grace window known is plain grey "Offline"', () => {
    expect(view({ online: false, pendingCount: 4 })).toMatchObject({ tone: 'off', label: 'Offline', waiting: 4 });
  });
  it('Offline always says the days left: grey while far, amber when near', () => {
    const far = { daysLeft: 20 };
    expect(view({ online: false, grace: far, graceNear: graceNearlyUp(far) })).toMatchObject({ tone: 'off', label: 'Offline, 20 days left' });
    const edge = { daysLeft: GRACE_WARN_DAYS + 1 };
    expect(view({ online: false, grace: edge, graceNear: graceNearlyUp(edge) })).toMatchObject({ tone: 'off', label: `Offline, ${GRACE_WARN_DAYS + 1} days left` });
    const near = { daysLeft: GRACE_WARN_DAYS };
    expect(view({ online: false, grace: near, graceNear: graceNearlyUp(near) })).toMatchObject({ tone: 'grace', label: `Offline, ${GRACE_WARN_DAYS} days left` });
    const one = { daysLeft: 1 };
    expect(view({ online: false, grace: one, graceNear: graceNearlyUp(one) })).toMatchObject({ tone: 'grace', label: 'Offline, 1 day left' });
  });
  it('Offline with the deadline near is amber and says the days (graceNear alone)', () => {
    expect(view({ online: false, graceNear: { daysLeft: 3 } })).toMatchObject({ tone: 'grace', label: 'Offline, 3 days left' });
  });
  it('online, the grace window says nothing', () => {
    expect(view({ online: true, grace: { daysLeft: 20 } })).toMatchObject({ tone: 'quiet', label: 'Synced' });
  });
  it('Not sent is red and wins over everything', () => {
    const v = view({ online: false, syncing: true, pendingCount: 5, failedCount: 2, failedBills: 2, graceNear: { daysLeft: 1 } });
    expect(v).toMatchObject({ tone: 'bad', label: '2 bills not sent', waiting: 3 });
  });
  it('refused only: red, and nothing waiting', () => {
    expect(view({ pendingCount: 1, failedCount: 1 })).toMatchObject({ tone: 'bad', label: '1 change not sent', waiting: 0 });
  });
  it('order: offline beats N to send, N to send beats syncing', () => {
    expect(view({ online: false, pendingCount: 2 }).tone).toBe('off');
    expect(view({ syncing: true, pendingCount: 2 }).tone).toBe('wait');
  });
});

describe('grace deadline', () => {
  it('warns at the banner threshold and not before', () => {
    expect(graceNearlyUp({ daysLeft: GRACE_WARN_DAYS })).toEqual({ daysLeft: GRACE_WARN_DAYS });
    expect(graceNearlyUp({ daysLeft: GRACE_WARN_DAYS + 1 })).toBe(null);
    expect(graceNearlyUp(null)).toBe(null);
  });
});

describe('syncedAgo', () => {
  const now = Date.parse('2026-12-06T10:44:00+05:30');
  it('says how long ago, or null past a day', () => {
    expect(syncedAgo(null, now)).toBe(null);
    expect(syncedAgo('2026-12-06T10:43:30+05:30', now)).toBe('just now');
    expect(syncedAgo('2026-12-06T10:42:00+05:30', now)).toBe('2 min ago');
    expect(syncedAgo('2026-12-06T07:40:00+05:30', now)).toBe('3 h ago');
    expect(syncedAgo('2026-12-04T10:00:00+05:30', now)).toBe(null);
  });
});

describe('offline with bills kept on this computer', () => {
  it('says how many bills are waiting, after the days left', () => {
    expect(view({ online: false, pendingCount: 3, pendingBills: 3, grace: { daysLeft: 20 } }).label)
      .toBe('Offline, 20 days left · 3 bills waiting to send');
    expect(view({ online: false, pendingCount: 1, pendingBills: 1 }).label).toBe('Offline · 1 bill waiting to send');
  });
  it('online, or no bills waiting: the label is as before', () => {
    expect(view({ online: false, pendingCount: 2, pendingBills: 0 }).label).toBe('Offline');
    expect(view({ online: true, pendingCount: 2, pendingBills: 2 }).label).toBe('2 to send');
  });
  it('a refused bill still wins', () => {
    expect(view({ online: false, pendingCount: 2, failedCount: 1, failedBills: 1, pendingBills: 1 }).label).toBe('1 bill not sent');
  });
});
