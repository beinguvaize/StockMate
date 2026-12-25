/** A Day Book write reads the day's row first: a closed day is never written. */
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import React, { act } from 'react';
import { installMiniDom } from '../test/miniDom';
import { fakePostgrest } from '../lib/fakePostgrest.testutil.js';
import { mayHaveCommitted } from '../lib/serverReach';

const server = vi.hoisted(() => ({ client: null }));
vi.mock('../lib/supabase', () => ({ supabase: { from: (...a) => server.client.from(...a), rpc: (...a) => server.client.rpc(...a) } }));
vi.mock('./useRefetchOnFocus', () => ({ default: () => {} }));
vi.mock('./usePageRead', () => ({ usePageRead: () => {} }));

const { createClient } = await import('@supabase/supabase-js');
const { createRoot } = await import('react-dom/client');
const { useDayBookData } = await import('./useDayBookData');

const ALL = '00000000-0000-0000-0000-000000000000';
const day = (over) => ({ id: 'D1', tenant_id: 't1', location_id: ALL, date: '2026-12-10', deleted_at: null, opening_balance: 100, is_closed: false, ...over });

let dom; let root; let pg; let hook;
beforeEach(() => { dom = installMiniDom(); });
afterEach(async () => { await act(async () => { root.unmount(); }); });

const open = async (row) => {
  pg = fakePostgrest({ day_book: [row], sales: [], expenses: [], purchases: [], client_payments: [], supplier_payments: [], account_transactions: [] }, {});
  server.client = createClient('https://fake.supabase.co', 'anon', { global: { fetch: pg.fetch } });
  const Probe = () => { hook = useDayBookData('t1', '2026-12-10'); return null; };
  root = createRoot(dom.container);
  await act(async () => { root.render(<Probe />); });
  await act(async () => { await new Promise((r) => setTimeout(r, 50)); });
};
const writes = () => pg.requests.filter((r) => r.table === 'day_book' && r.method !== 'GET');
const save = async () => {
  let res;
  await act(async () => { res = await hook.updateDayBook({ date: '2026-12-10', location_id: ALL, opening_balance: 5 }); });
  return res;
};

describe('a Day Book write', () => {
  it('goes through on an open day', async () => {
    await open(day());
    await save();   // the stand-in has no upsert: only that it was sent matters
    expect(writes()).toHaveLength(1);
  });

  it('is held back on a day closed since the page read it', async () => {
    await open(day());
    pg.db.day_book[0].is_closed = true;
    const { error } = await save();
    expect(error.message).toMatch(/already closed/);
    expect(mayHaveCommitted(error)).toBe(false);
    expect(writes()).toHaveLength(0);
  });

  it('is held back when the row cannot be read', async () => {
    await open(day());
    const real = server.client;
    server.client = createClient('https://fake.supabase.co', 'anon', { global: { fetch: async () => new Response('{"message":"down"}', { status: 500 }) } });
    const { error } = await save();
    server.client = real;
    expect(error.message).toMatch(/nothing was saved/);
    expect(mayHaveCommitted(error)).toBe(false);
    expect(writes()).toHaveLength(0);
  });
});
