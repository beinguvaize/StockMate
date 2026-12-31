import React from 'react';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';

/** The Dashboard's saved figures, list answers and business day, mounted for real. */
const state = { localFirst: true };
const server = { answer: null };
vi.mock('../lib/supabase', () => ({ supabase: { rpc: async () => server.answer } }));
vi.mock('./usePageRead', () => ({ usePageRead: () => {} }));
vi.mock('../lib/offline/hookAdapter', () => ({ isElectron: () => false }));
vi.mock('../lib/offline/mode', () => ({ localFirstEnabled: () => state.localFirst }));

const { installMiniDom } = await import('../test/miniDom.js');
const { readSavedFigure } = await import('../lib/dashboardSaved.js');
const { listReadStarted } = await import('../lib/listAnswers.js');
const { readLane } = await import('../lib/readLane.js');
const { useSavedFigure, useListAnswer, useBusinessToday, useDashboardBalances, LANDING_MS, ASK_MS } = await import('./useDashboardReads.js');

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

describe('why Cash balance and You owe could not be read', () => {
  const lost = { message: 'TypeError: Failed to fetch', details: 'TypeError: Failed to fetch\n    at window.fetch (index-abc.js:1:2)', hint: '', code: '' };
  it.each([
    ['no internet', false, lost, 'no internet connection'],
    ['no answer', true, lost, 'the server did not answer'],
    ['no answer, Safari', true, { ...lost, message: 'TypeError: Load failed' }, 'the server did not answer'],
    ['a gateway\'s page', true, { message: '<html>\r\n<head><title>502 Bad Gateway</title></head>\r\n</html>' }, 'the server did not answer'],
    ['a gateway\'s code', true, { message: 'error code: 521' }, 'the server did not answer'],
    ['a page that names no gateway', true, { message: '<!DOCTYPE html><title>Down</title>' }, 'the server did not answer'],
    ['a gateway\'s line', true, { message: '521: Web server is down' }, 'the server did not answer'],
    ['a gateway\'s time limit', true, { message: 'upstream request timeout' }, 'the server did not answer'],
    ['an empty answer', true, { message: '' }, 'the server did not answer'],
    ['an answer with nothing in it', true, {}, 'the server did not answer'],
    ['refused with a code and no words', true, { message: '', code: '42501' }, 'the server gave no reason (42501)'],
    ['refused: the server\'s own words', true, { message: 'permission denied', hint: 'Ask the owner' }, 'permission denied · Ask the owner'],
  ])('%s', async (_n, onLine, error, words) => {
    vi.stubGlobal('navigator', { onLine });
    vi.spyOn(console, 'error').mockImplementation(() => {});
    server.answer = { data: null, error };
    const show = await mount(() => useDashboardBalances('A', '2026-12-25'));
    await show({}); await act(async () => {});
    expect([out.owedError, out.cashError]).toEqual([words, words]);
    expect(out.owed).toBe(null);
  });
});

describe('has the server answered for this list', () => {
  const use = ({ rows, ...o }) => useListAnswer('clients', 'A', rows, o);
  const query = (tenant = 'A') => ({ url: new URL(`https://x.supabase.co/rest/v1/clients?select=*&tenant_id=eq.${tenant}`) });
  /** A whole read: `gave` is its rows, or null when it failed. */
  const read = (gave, tenant) => act(async () => { listReadStarted(query(tenant))(gave); });
  const one = [{ id: 1 }];

  it("answered once the server's rows are on screen, never by the device's copy", async () => {
    const show = await mount(use);
    await show({ rows: [] });
    expect(out).toBe('waiting');
    await read([{ id: 1 }, { id: 2 }]);
    expect(out).toBe('waiting');       // answered, but its rows are not here yet
    await show({ rows: [] });          // the copy, put back as a new empty array
    expect(out).toBe('waiting');
    await show({ rows: one });         // an old copy with only some of them
    expect(out).toBe('waiting');
    await show({ rows: [{ id: 2 }, { id: 1 }] });
    expect(out).toBe('answered');
    await read(null); await show({ rows: one });   // a later re-read does not take it back
    expect(out).toBe('answered');
    await show({ rows: [] });          // but rows the server gave are never "none"
    expect(out).toBe('failed');
  });

  it('the server said none: none', async () => {
    const show = await mount(use);
    await show({ rows: [] });
    await read([]);
    expect(out).toBe('answered');
    await read(null); await show({ rows: [] });
    expect(out).toBe('answered');
  });

  it('a failed read then the copy again is still failed', async () => {
    const show = await mount(use);
    await show({ rows: [] });
    await read(null); await show({ rows: [] });
    expect(out).toBe('failed');
  });

  it("another shop's answer, and an earlier visit's, do not count", async () => {
    listReadStarted(query())([]);
    const show = await mount(use);
    await show({ rows: [] });
    expect(out).toBe('waiting');
    await read([], 'B');
    await show({ rows: [] });
    expect(out).toBe('waiting');
    let finish;
    await act(async () => { finish = listReadStarted(query()); });
    expect(out).toBe('waiting');       // the earlier answer is not carried into this read
    await act(async () => { finish(null); });
    expect(out).toBe('failed');
  });

  it('failed when offline, and when its rows never arrive', async () => {
    const show = await mount(use);
    await show({ rows: [], online: false });
    expect(out).toBe('failed');
    await show({ rows: [], online: true });
    await read(one);
    expect(out).toBe('waiting');
    await act(async () => { await vi.advanceTimersByTimeAsync(LANDING_MS); });
    expect(out).toBe('failed');
    await show({ rows: one });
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
    await act(async () => { answer = listReadStarted(query()); });
    expect(out).toBe('waiting');       // "Try again"
    await act(async () => { await vi.advanceTimersByTimeAsync(ASK_MS * 4); });
    expect(out).toBe('waiting');       // slow, but still out
    await act(async () => { answer([]); });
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
