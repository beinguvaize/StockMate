import { describe, it, expect } from 'vitest';
import { webSyncView, lastUpdatedWords } from './updatingView.js';

/** The web control's state order and words (approved websync board 02). */

const at = new Date(2026, 11, 6, 10, 12).getTime();

describe('webSyncView: order when two are true', () => {
  it('Offline beats Not up to date beats Updating beats Up to date', () => {
    const stale = { state: 'stale', error: 'boom', savedAt: at };
    expect(webSyncView({ online: false, status: stale, busy: true }).tone).toBe('off');
    expect(webSyncView({ online: true, status: stale }).tone).toBe('stale');
    expect(webSyncView({ online: true, status: { state: 'updating', savedAt: at } }).tone).toBe('upd');
    expect(webSyncView({ online: true, status: { state: 'ok' } }).tone).toBe('calm');
  });
  it('a Refresh now in flight shows Updating, even over an old failure', () => {
    expect(webSyncView({ status: { state: 'stale', error: 'old' }, busy: true }).label).toBe('Updating');
  });
  it('a failed Refresh now is Not up to date with its own reason, even if the store looks fine', () => {
    const v = webSyncView({ status: { state: 'ok' }, failure: 'permission denied' });
    expect(v).toMatchObject({ tone: 'stale', label: 'Not up to date', error: 'permission denied' });
  });
  it('the store\'s reason when the background check failed', () => {
    expect(webSyncView({ status: { state: 'stale', error: 'Failed to fetch', savedAt: at } }))
      .toMatchObject({ error: 'Failed to fetch', small: 'saved 10:12 am' });
  });
  it('the refill note and new rows are green "news"; the refill phrase wins', () => {
    const change = { key: 'sales', count: 2, at: Date.now() };
    expect(webSyncView({ status: { state: 'ok', change } }).label).toBe('Up to date · 2 new sales');
    expect(webSyncView({ status: { state: 'ok', change }, refill: { text: 'cash balance updated' } }).label)
      .toBe('Up to date · cash balance updated');
  });
});

describe('lastUpdatedWords', () => {
  it('time and minutes ago; nothing when unknown; the date past a day', () => {
    expect(lastUpdatedWords(at, at + 2 * 60_000)).toBe('10:12 am · 2 min ago');
    expect(lastUpdatedWords(null)).toBe('');
    expect(lastUpdatedWords(at, at + 2 * 86_400_000)).not.toContain('ago');
  });
});
