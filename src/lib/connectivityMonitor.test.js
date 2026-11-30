import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import {
  createConnectivityMonitor, OFFLINE_RETRY_MS, ONLINE_ACTIVE_MS, IDLE_AFTER_MS, CONFIRM_FAIL_MS,
} from './connectivityMonitor.js';

class FakeTarget {
  constructor() { this.l = {}; }
  addEventListener(t, f) { (this.l[t] ||= new Set()).add(f); }
  removeEventListener(t, f) { this.l[t]?.delete(f); }
  fire(t) { for (const f of [...(this.l[t] || [])]) f(); }
  count() { return Object.values(this.l).reduce((a, s) => a + s.size, 0); }
}

const flush = async () => { for (let i = 0; i < 5; i++) await Promise.resolve(); };

describe('connectivity monitor', () => {
  let win; let doc; let probe; let states; let reachable;
  const make = () => createConnectivityMonitor({
    probe, onChange: (s) => states.push(s), checkEvent: 'sm:connectivity-check',
    win, doc, now: () => Date.now(),
  });

  beforeEach(() => {
    vi.useFakeTimers();
    win = new FakeTarget();
    doc = new FakeTarget();
    doc.visibilityState = 'visible';
    reachable = true;
    probe = vi.fn(async () => reachable);
    states = [];
  });
  afterEach(() => { vi.useRealTimers(); });

  it('checks once on start, then every 5 min while in use -- not every 25 s', async () => {
    const m = make(); m.start(); await flush();
    expect(probe).toHaveBeenCalledTimes(1);
    await vi.advanceTimersByTimeAsync(4 * 60_000);
    expect(probe).toHaveBeenCalledTimes(1);
    win.fire('pointerdown');
    await vi.advanceTimersByTimeAsync(ONLINE_ACTIVE_MS - 4 * 60_000);
    expect(probe).toHaveBeenCalledTimes(2);
    m.stop();
  });

  it('an idle tab stops probing entirely; the next touch checks once', async () => {
    const m = make(); m.start(); await flush();
    await vi.advanceTimersByTimeAsync(ONLINE_ACTIVE_MS);       // one heartbeat
    expect(probe).toHaveBeenCalledTimes(2);
    await vi.advanceTimersByTimeAsync(24 * 60 * 60_000);       // a whole idle day
    expect(probe).toHaveBeenCalledTimes(2);
    win.fire('keydown'); await flush();
    expect(probe).toHaveBeenCalledTimes(3);
    m.stop();
  });

  it('never probes while the tab is hidden, and checks on return', async () => {
    const m = make(); m.start(); await flush();
    doc.visibilityState = 'hidden'; doc.fire('visibilitychange');
    win.fire('pointerdown');
    await vi.advanceTimersByTimeAsync(60 * 60_000);
    expect(probe).toHaveBeenCalledTimes(1);
    expect(m.scheduled).toBe(false);
    doc.visibilityState = 'visible'; doc.fire('visibilitychange'); await flush();
    expect(probe).toHaveBeenCalledTimes(2);
    m.stop();
  });

  it('a hidden tab at start makes no request at all', async () => {
    doc.visibilityState = 'hidden';
    const m = make(); m.start(); await vi.advanceTimersByTimeAsync(IDLE_AFTER_MS * 10);
    expect(probe).not.toHaveBeenCalled();
    m.stop();
  });

  it('shows offline only after two failures in a row, the second 5 s after the first', async () => {
    const m = make(); m.start(); await flush();
    reachable = false;
    win.fire('offline'); await flush();
    expect(states.at(-1)).toBe(true);               // one failure is not enough
    await vi.advanceTimersByTimeAsync(CONFIRM_FAIL_MS);
    expect(states.at(-1)).toBe(false);
    expect(probe).toHaveBeenCalledTimes(3);
    m.stop();
  });

  it('while offline, retries every 30 s even when idle, and recovers on the first success', async () => {
    const m = make(); m.start(); await flush();
    reachable = false;
    win.fire('offline'); await flush();
    await vi.advanceTimersByTimeAsync(CONFIRM_FAIL_MS);
    expect(m.online).toBe(false);
    const before = probe.mock.calls.length;
    await vi.advanceTimersByTimeAsync(OFFLINE_RETRY_MS * 3);
    expect(probe.mock.calls.length - before).toBe(3);
    reachable = true;
    await vi.advanceTimersByTimeAsync(OFFLINE_RETRY_MS);
    expect(m.online).toBe(true);
    m.stop();
  });

  it('a failed request asks for a check right away (online event too)', async () => {
    const m = make(); m.start(); await flush();
    win.fire('sm:connectivity-check'); await flush();
    expect(probe).toHaveBeenCalledTimes(2);
    win.fire('online'); await flush();
    expect(probe).toHaveBeenCalledTimes(3);
    m.stop();
  });

  it('collapses overlapping checks into one request', async () => {
    let release; probe = vi.fn(() => new Promise((r) => { release = r; }));
    const m = make(); m.start();
    win.fire('online'); win.fire('sm:connectivity-check'); win.fire('offline');
    expect(probe).toHaveBeenCalledTimes(1);
    release(true); await flush();
    m.stop();
  });

  it('stop removes every listener and timer', async () => {
    const m = make(); m.start(); await flush();
    m.stop();
    expect(win.count() + doc.count()).toBe(0);
    await vi.advanceTimersByTimeAsync(ONLINE_ACTIVE_MS * 3);
    expect(probe).toHaveBeenCalledTimes(1);
  });

  it('a day of one idle visible tab costs a handful of requests, not ~4,000', async () => {
    const m = make(); m.start();
    await vi.advanceTimersByTimeAsync(24 * 60 * 60_000);
    expect(probe.mock.calls.length).toBeLessThanOrEqual(2);
    m.stop();
  });
});

describe('probeConnectivity', () => {
  it('is a simple GET (no headers, so no preflight) and falls back to the header on 401', async () => {
    vi.resetModules();
    vi.stubEnv('VITE_SUPABASE_URL', 'https://x.supabase.co');
    vi.stubEnv('VITE_SUPABASE_ANON_KEY', 'anon');
    const { probeConnectivity } = await import('./supabase.js');
    const calls = [];
    const ok = await probeConnectivity(1000, async (u, init) => { calls.push([u, init]); return { ok: true, status: 200 }; });
    expect(ok).toBe(true);
    expect(calls[0][0]).toBe('https://x.supabase.co/auth/v1/health?apikey=anon');
    expect(calls[0][1].headers).toBeUndefined();
    expect(calls[0][1].method).toBe('GET');

    calls.length = 0;
    const res = [{ ok: false, status: 401 }, { ok: true, status: 200 }];
    expect(await probeConnectivity(1000, async (u, init) => { calls.push([u, init]); return res.shift(); })).toBe(true);
    expect(calls[1][0]).toBe('https://x.supabase.co/auth/v1/health');
    expect(calls[1][1].headers).toEqual({ apikey: 'anon' });

    expect(await probeConnectivity(1000, async () => { throw new TypeError('Failed to fetch'); })).toBe(false);
    vi.unstubAllEnvs();
  });
});
