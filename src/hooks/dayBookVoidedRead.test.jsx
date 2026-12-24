import React from 'react';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { installMiniDom } from '../test/miniDom.js';

/** The Day Book's "Voided" labels for bills of other days: late and failed reads. */

// Each day has one cash row for a bill of an earlier day. The label reads are
// held here until the test answers them.
const held = [];
const answerFor = (table, q) => {
  if (table === 'sales' && q.in) return new Promise((resolve) => held.push({ ids: q.in, resolve }));
  if (table === 'account_transactions' && q.eq.ref_type === 'SALE') {
    const date = q.eq.date;
    return { data: date ? [{ id: `T-${date}`, tenant_id: 't1', date, ref_type: 'SALE', ref_id: `old-${date}`, direction: 'IN', amount: 10 }] : [] };
  }
  return { data: [] };
};
const builder = (table) => {
  const q = { eq: {}, in: null };
  const b = new Proxy({}, {
    get: (_, key) => {
      if (key === 'then') return (ok, no) => Promise.resolve(answerFor(table, q)).then(ok, no);
      return (col, val) => { if (key === 'eq') q.eq[col] = val; if (key === 'in') q.in = val; return b; };
    },
  });
  return b;
};
vi.mock('../lib/supabase', () => ({ supabase: { from: (t) => builder(t) } }));
vi.mock('../lib/offline/hookAdapter', () => ({ fetchWithCache: async (_, run) => ({ data: (await run()).data || [], error: null }) }));
vi.mock('./useRefetchOnFocus', () => ({ default: () => {} }));
vi.mock('./usePageRead', () => ({ usePageRead: () => {} }));

globalThis.React = React;

let dom; let root; let act; let useDayBookData; const seen = {};
const Probe = ({ date }) => { const v = useDayBookData('t1', date); React.useEffect(() => { seen.data = v; }); return null; };
const settle = () => act(async () => { await new Promise((r) => setTimeout(r, 0)); });
const show = async (date) => { await act(async () => { root.render(<Probe date={date} />); }); await settle(); };
const answer = async (date, res) => {
  const i = held.findIndex((h) => h.ids[0] === `old-${date}`);
  const [h] = held.splice(i, 1);
  await act(async () => { h.resolve(res); });
  await settle();
};
const ok = (date) => ({ data: [{ id: `old-${date}` }] });

beforeEach(async () => {
  held.length = 0;
  dom = installMiniDom();
  ({ act } = await import('react'));
  const { createRoot } = await import('react-dom/client');
  ({ useDayBookData } = await import('./useDayBookData.js'));
  root = createRoot(dom.container);
});
afterEach(async () => { await act(async () => { root.unmount(); }); dom.cleanup(); vi.restoreAllMocks(); });

describe('voided labels for bills of other days', () => {
  it('a late answer for a day already left does not wipe the day on screen', async () => {
    await show('2026-12-10');
    await show('2026-12-09');
    await answer('2026-12-09', ok('2026-12-09'));
    await answer('2026-12-10', ok('2026-12-10'));
    expect(seen.data.voidedBillIds).toEqual(['old-2026-12-09']);
  });

  it('a failed refresh keeps the labels already known for the day', async () => {
    vi.spyOn(console, 'warn').mockImplementation(() => {});
    await show('2026-12-10');
    await answer('2026-12-10', ok('2026-12-10'));
    await act(async () => { await seen.data.refetch(); });
    await answer('2026-12-10', { error: { message: 'offline' } });
    expect(seen.data.voidedBillIds).toEqual(['old-2026-12-10']);
  });

  it('a later successful answer replaces them', async () => {
    await show('2026-12-10');
    await answer('2026-12-10', ok('2026-12-10'));
    await act(async () => { await seen.data.refetch(); });
    await answer('2026-12-10', { data: [] });
    expect(seen.data.voidedBillIds).toEqual([]);
  });
});
