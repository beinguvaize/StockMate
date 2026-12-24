import { describe, it, expect, vi, beforeEach } from 'vitest';

const on = { web: true, desktop: false, ops: [], syncs: 0 };
vi.mock('./offline/mode', () => ({ localFirstEnabled: () => on.web, isElectron: () => on.desktop }));
vi.mock('./offline/outbox', () => ({ allOps: async () => on.ops }));
vi.mock('./offline/syncEngine.js', () => ({ syncNow: async () => { on.syncs += 1; on.ops = []; } }));
const { billSentFirst } = await import('./billSentFirst');

const waiting = [{ table: 'process_sale', payload: { p_id: 'S1' } }];
beforeEach(() => Object.assign(on, { web: true, desktop: false, ops: waiting, syncs: 0 }));

describe('billSentFirst', () => {
  it('a bill already on the server: nothing to wait for', async () => {
    expect(await billSentFirst('S2')).toBeNull();
    expect(on.syncs).toBe(0);
  });
  it('a waiting bill is sent by the existing sync first', async () => {
    expect(await billSentFirst('S1')).toBeNull();
    expect(on.syncs).toBe(1);
  });
  it('offline: the plain "still being saved" error', async () => {
    vi.stubGlobal('navigator', { onLine: false });
    expect((await billSentFirst('S1')).message).toContain('still being saved');
    vi.unstubAllGlobals();
  });
  it('the desktop queues the payment behind the bill, and a plain web shop has no outbox: no wait', async () => {
    on.desktop = true;
    expect(await billSentFirst('S1')).toBeNull();
    Object.assign(on, { desktop: false, web: false });
    expect(await billSentFirst('S1')).toBeNull();
    expect(on.syncs).toBe(0);
  });
});
