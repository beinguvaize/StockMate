import React from 'react';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';

/** The Dashboard's saved figures, list answers and business day, mounted for real. */
const state = { localFirst: true };
vi.mock('../lib/supabase', () => ({ supabase: {} }));
vi.mock('./usePageRead', () => ({ usePageRead: () => {} }));
vi.mock('../lib/offline/hookAdapter', () => ({ isElectron: () => false }));
vi.mock('../lib/offline/mode', () => ({ localFirstEnabled: () => state.localFirst }));

const { installMiniDom } = await import('../test/miniDom.js');
const { readSavedFigure } = await import('../lib/dashboardSaved.js');
const { fromServer, trackList } = await import('../lib/listAnswers.js');
const { readLane } = await import('../lib/readLane.js');
const { useSavedFigure, useListAnswer, useBusinessToday, LANDING_MS, ASK_MS } = await import('./useDashboardReads.js');

let dom; let root; let act; let out;
const mount = async (use) => {
  const { createRoot } = await import('react-dom/client');
  ({ act } = await import('react'));
  const Probe = (p) => { out = use(p); return null; };
  root = createRoot(dom.container);
  return (props) => act(async () => { root.render(<Probe {...props} />); });
};

beforeEach(() => {
  vi.useFakeTimers();
  state.localFirst = true;
  readLane.release();
  dom = installMiniDom();
  const m = new Map();
  vi.stubGlobal('localStorage', { getItem: (k) => m.get(k) ?? null, setItem: (k, v) => m.set(k, String(v)), removeItem: (k) => m.delete(k) });
});
afterEach(async () => {
  await act(async () => root.unmount());
  vi.unstubAllGlobals(); dom.cleanup(); vi.useRealTimers();
});

it('a figure from 10:00 mounted again at 14:00 is still saved as 10:00', async () => {
  const ten = new Date('2026-12-23T04:30:00Z').getTime();
  vi.setSystemTime(ten + 4 * 3600_000);
  const show = await mount(({ fresh, at }) => useSavedFigure('u1', 'A', 'kpis', 'd', fresh, at));
  await show({ fresh: { today_sales: 5 }, at: ten });
  expect(readSavedFigure('u1', 'A', 'kpis', 'd').at).toBe(ten);
  await show({ fresh: null, at: null });
  expect(out).toEqual({ value: { today_sales: 5 }, at: ten });
});

describe('has the server answered for this list', () => {
  const use = ({ rows, ...o }) => useListAnswer('clients', 'A', rows, o);
  const read = (query, tenant = 'A') => act(async () => { await trackList('clients', tenant, query)().catch(() => {}); });
  const ok = async () => ({ data: [], error: null });
  const bad = async () => ({ data: [], error: new Error('500') });

  it("answered only by the server's own array, never by the device's copy", async () => {
    const show = await mount(use);
    await show({ rows: [] });
    expect(out).toBe('waiting');
    await read(ok);
    expect(out).toBe('waiting');       // answered, but its rows are not here yet
    await show({ rows: [] });          // the copy, put back as a new empty array
    expect(out).toBe('waiting');
    await show({ rows: fromServer([]) });
    expect(out).toBe('answered');
    await read(bad); await show({ rows: [] });   // a later re-read does not take it back
    expect(out).toBe('answered');
  });

  it('a failed read then the copy again is still failed, however the read fails', async () => {
    const show = await mount(use);
    await show({ rows: [] });
    for (const query of [bad, async () => { throw new Error('no internet'); }]) {
      await read(query); await show({ rows: [] });   // eslint-disable-line no-await-in-loop
      expect(out).toBe('failed');
    }
  });

  it('the server gave rows but the screen has none: not "there are none"', async () => {
    const show = await mount(use);
    await show({ rows: fromServer([{ id: 1 }]) });
    expect(out).toBe('answered');
    await show({ rows: [{ id: 1 }] }); expect(out).toBe('answered');
    await show({ rows: [], online: false }); expect(out).toBe('failed');
  });

  it("another shop's answer does not count", async () => {
    const show = await mount(use);
    await show({ rows: [] });
    await read(ok, 'B');
    await show({ rows: [] });
    expect(out).toBe('waiting');
  });

  it('failed when offline, and when its rows never arrive', async () => {
    const show = await mount(use);
    await show({ rows: [], online: false });
    expect(out).toBe('failed');
    await show({ rows: [], online: true });
    await read(ok);
    expect(out).toBe('waiting');
    await act(async () => { await vi.advanceTimersByTimeAsync(LANDING_MS); });
    expect(out).toBe('failed');
    await show({ rows: fromServer([]) });
    expect(out).toBe('answered');
  });

  it('says loading only while a read is out', async () => {
    const show = await mount(use);
    await show({ rows: [], online: false });
    await act(async () => { await vi.advanceTimersByTimeAsync(ASK_MS * 4); });
    await show({ rows: [], online: true });
    expect(out).toBe('waiting');       // about to be asked
    await act(async () => { await vi.advanceTimersByTimeAsync(ASK_MS); });
    expect(out).toBe('failed');        // nobody asked
    let answer;
    await act(async () => { trackList('clients', 'A', () => new Promise((r) => { answer = r; }))(); });
    expect(out).toBe('waiting');       // "Try again"
    await act(async () => { await vi.advanceTimersByTimeAsync(ASK_MS * 4); });
    expect(out).toBe('waiting');       // slow, but still out
    await act(async () => { answer({ data: [], error: null }); });
    await show({ rows: fromServer([]) });
    expect(out).toBe('answered');
  });

  it('a shop that is not local-first goes by loading and freshness', async () => {
    state.localFirst = false;
    const show = await mount(use);
    await show({ rows: [], loading: true }); expect(out).toBe('waiting');
    await show({ rows: [], freshness: { savedCopy: true } }); expect(out).toBe('waiting');
    await show({ rows: [], freshness: { savedCopy: true, error: 'x' } }); expect(out).toBe('failed');
    await show({ rows: [] }); expect(out).toBe('answered');
  });
});

it('the business day turns at midnight in India with the page left open', async () => {
  vi.setSystemTime(new Date('2026-12-23T18:29:50Z'));   // 23:59:50 IST
  const show = await mount(() => useBusinessToday());
  await show({});
  expect(out).toBe('2026-12-23');
  await act(async () => { await vi.advanceTimersByTimeAsync(20_000); });
  expect(out).toBe('2026-12-24');
});
