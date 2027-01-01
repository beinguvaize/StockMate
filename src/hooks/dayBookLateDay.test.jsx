import React from 'react';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { installMiniDom } from '../test/miniDom.js';

/**
 * The Day Book shows one day. An answer for a day the user has left must never
 * put that day's rows on screen under another date.
 */

const A = '2026-12-10';
const B = '2026-12-09';
const C = '2026-12-08';
// A closed day before both, so the days between are read too (the gap).
const ANCHOR = { id: 'DB', date: '2026-12-01', is_closed: true, closing_balance: 100 };

const held = [];      // reads not answered yet: { key, resolve }
const fail = new Set();
let hold = true;
// The saved copy (on for every web shop): a failed or slow read does not throw,
// it answers with the copy (empty here: the day is not in it) AND an error.
let saved = false;
let slow = false;
let failOne = null;   // one read of the day that fails, by table or ref_type

// Every money read gets one row whose id says which day's read it came from.
const rowsFor = (table, q) => {
  const date = q.eq.date || `between:${q.lt.date}`;
  const rowDate = q.eq.date || '2026-12-05';
  const ref = q.eq.ref_type || q.in?.[0];
  return [{ id: `${ref || table}@${date}`, tenant_id: 't1', date: rowDate, ref_type: ref, account_id: 'CASH1' }];
};
const answerFor = (table, q) => {
  if (table === 'day_book') return fail.has('book') ? { data: null, error: { message: 'no book' } } : { data: [ANCHOR] };
  if (table === 'sales' && q.in) return { data: [] };
  // Of the shop, not of a day.
  if (table === 'accounts') return { data: [{ id: 'CASH1', tenant_id: 't1', type: 'CASH' }] };
  const key = q.eq.date || q.lt.date;
  const res = () => (fail.has(key) || failOne === (q.eq.ref_type || table) ? { data: null, error: { message: 'no answer' } } : { data: rowsFor(table, q) });
  if (!hold) return res();
  return new Promise((resolve) => held.push({ key, resolve: () => resolve(res()) }));
};
const builder = (table) => {
  const q = { eq: {}, gt: {}, lt: {}, in: null };
  const b = new Proxy({}, {
    get: (_, op) => {
      if (op === 'then') return (ok, no) => Promise.resolve(answerFor(table, q)).then(ok, no);
      return (col, val) => { if (q[op] && op !== 'in') q[op][col] = val; if (op === 'in') q.in = val; return b; };
    },
  });
  return b;
};
vi.mock('../lib/supabase', () => ({ supabase: { from: (t) => builder(t) } }));
// Without the saved copy the query runs and a failed one throws.
vi.mock('../lib/offline/hookAdapter', () => ({
  fetchWithCache: async (_, run) => {
    const sent = run();
    // Timed out: the copy is handed back while the query is still on its way.
    if (saved && slow) return { data: [], error: new Error('timed out') };
    const r = await sent;
    if (r.error && saved) return { data: [], error: r.error };
    if (r.error) throw r.error;
    return { data: r.data, error: null };
  },
}));
vi.mock('./useRefetchOnFocus', () => ({ default: () => {} }));
vi.mock('./usePageRead', () => ({ usePageRead: () => {} }));

globalThis.React = React;

let dom; let root; let act; let useDayBookData; const seen = {};
const Probe = ({ date }) => { const v = useDayBookData('t1', date); seen.data = v; return null; };
const settle = () => act(async () => { await new Promise((r) => setTimeout(r, 0)); });
const show = async (date) => { await act(async () => { root.render(<Probe date={date} />); }); await settle(); };
/** Answer the day's reads and the gap reads held for `date`. */
const answer = async (date) => {
  const mine = held.filter((h) => h.key === date);
  for (const h of mine) held.splice(held.indexOf(h), 1);
  await act(async () => { mine.forEach((h) => h.resolve()); });
  await settle();
};
const LISTS = ['sales', 'expenses', 'purchases', 'clientPayments', 'supplierPayments', 'saleReceipts', 'clientRefunds', 'purchaseMoney', 'otherCash'];
/** The days whose rows are on screen, over every list and the gap. */
const onScreen = () => [...new Set(LISTS.flatMap((k) => [...seen.data[k], ...(seen.data.gap[k] || [])]).map((r) => r.id.split('@')[1].replace('between:', '')))];

beforeEach(async () => {
  held.length = 0; fail.clear(); hold = true; saved = false; slow = false; failOne = null;
  vi.spyOn(console, 'error').mockImplementation(() => {});
  dom = installMiniDom();
  ({ act } = await import('react'));
  const { createRoot } = await import('react-dom/client');
  ({ useDayBookData } = await import('./useDayBookData.js'));
  root = createRoot(dom.container);
});
afterEach(async () => { await act(async () => { root.unmount(); }); dom.cleanup(); vi.restoreAllMocks(); });

describe('a slow read for a day already left', () => {
  it('arriving after the new day\'s answer does not replace it', async () => {
    await show(A);
    await show(B);
    await answer(B);
    await answer(A);
    expect(onScreen()).toEqual([B]);
    expect(seen.data.loading).toBe(false);
  });

  it('arriving before the new day\'s answer is not shown under the new date', async () => {
    await show(A);
    await show(B);
    await answer(A);
    expect(onScreen()).toEqual([]);
    expect(seen.data.loading).toBe(true);
    await answer(B);
    expect(onScreen()).toEqual([B]);
  });

  it('stepping away and back keeps the newest answer', async () => {
    await show(A);
    await show(B);
    await show(C);
    await answer(C);
    await answer(B);
    await answer(A);
    expect(onScreen()).toEqual([C]);
  });
});

describe('the rows already on screen', () => {
  it('are not left under the next date while it is being read', async () => {
    hold = false;
    await show(A);
    expect(onScreen()).toEqual([A]);
    hold = true;
    await show(B);
    expect(onScreen()).toEqual([]);
    expect(seen.data.loading).toBe(true);
  });

  it('are not left under the next date when its read fails', async () => {
    hold = false;
    await show(A);
    fail.add(B);
    await show(B);
    expect(onScreen()).toEqual([]);
    expect(seen.data.loading).toBe(false);
    expect(seen.data.error).toBe('no answer');
  });

  it('stay when a refresh of the same day fails', async () => {
    hold = false;
    await show(A);
    fail.add(A);
    await act(async () => { await seen.data.refetch(); });
    expect(onScreen()).toEqual([A]);
    expect(seen.data.error).toBe('no answer');
  });

  it('a refresh held from the day already left changes nothing', async () => {
    hold = false;
    await show(A);
    const old = seen.data.refetch;
    await show(B);
    await act(async () => { await old(); });
    expect(onScreen()).toEqual([B]);
  });
});

describe('a day that could not be read', () => {
  it('says so for a newly picked day, until a retry reads it', async () => {
    hold = false;
    await show(A);
    expect(seen.data.unread).toBe(false);
    fail.add(B);
    await show(B);
    expect(seen.data.unread).toBe(true);
    fail.delete(B);
    await act(async () => { await seen.data.refetch(); });
    expect(seen.data.unread).toBe(false);
  });

  it('does not say so when only a refresh of a read day fails', async () => {
    hold = false;
    await show(A);
    fail.add(A);
    await act(async () => { await seen.data.refetch(); });
    expect(seen.data.unread).toBe(false);
  });

  it('says so when the day book itself could not be read', async () => {
    hold = false;
    fail.add('book');
    await show(A);
    expect(seen.data.unread).toBe(true);
  });
});

describe('with the saved copy, a read that returns rows and an error', () => {
  beforeEach(() => { saved = true; hold = false; });
  const retry = () => act(async () => { await seen.data.refetch(); });

  it('leaves a newly picked day unread when one read fails', async () => {
    failOne = 'SALE';
    await show(A);
    expect(seen.data.unread).toBe(true);
    expect(seen.data.loading).toBe(false);
    expect(seen.data.error).toBe('no answer');
    failOne = null;
    await retry();
    expect(seen.data.unread).toBe(false);
    expect(onScreen()).toEqual([A]);
  });

  it('is unread when only the days behind the carried opening failed', async () => {
    fail.add(A);                       // the key of the gap reads is the day's too
    await show(A);
    expect(seen.data.unread).toBe(true);
  });

  it('is unread after a timeout until the late answer, which corrects it', async () => {
    hold = true; slow = true;
    await show(A);
    expect(seen.data.unread).toBe(true);
    expect(onScreen()).toEqual([]);
    await answer(A);
    expect(onScreen()).toEqual([A]);
    expect(seen.data.unread).toBe(false);
    expect(seen.data.error).toBe(null);
  });

  it('stays unread when the late answer is a failure too', async () => {
    hold = true; slow = true;
    await show(A);
    fail.add(A);
    await answer(A);
    expect(seen.data.unread).toBe(true);
    expect(onScreen()).toEqual([]);
  });

  it('ignores a late answer for a day already left', async () => {
    hold = true; slow = true;
    await show(A);
    await show(B);
    await answer(A);
    expect(onScreen()).toEqual([]);
    expect(seen.data.unread).toBe(true);
    await answer(B);
    expect(onScreen()).toEqual([B]);
  });

  it('keeps the figures of a read day when its refresh answers from the copy', async () => {
    await show(A);
    fail.add(A);
    await retry();
    expect(onScreen()).toEqual([A]);
    expect(seen.data.unread).toBe(false);
  });
});
