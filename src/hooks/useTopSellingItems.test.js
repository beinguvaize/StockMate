import { describe, it, expect, vi } from 'vitest';
import { createClient } from '@supabase/supabase-js';
import { fakePostgrest } from '../lib/fakePostgrest.testutil.js';
import { hydrateSales } from '../lib/saleLines.js';
import { rankTopSelling } from '../lib/topSelling.js';

vi.mock('../lib/supabase', () => ({ supabase: {} }));
const { readTopSellingSales } = await import('./useTopSellingItems.js');

const T = 'shop-a';
const sales = Array.from({ length: 1300 }, (_, k) => {
  const i = k + 1;
  const day = `2026-${String(1 + (i % 11)).padStart(2, '0')}-${String(1 + (i % 28)).padStart(2, '0')}`;
  return {
    id: `SAL-${i}`, tenant_id: T, deleted_at: i % 50 === 0 ? '2026-11-01T00:00:00Z' : null,
    date: day, status: i % 40 === 0 ? 'VOID' : 'COMPLETED', paymentStatus: 'PAID', voided_at: null,
    items: [{ id: 'BLOB', name: 'blob copy', quantity: 1, rate: 1 }],
    // Every 9th sale has no table rows: the blob is its lines (hydrateSale's fallback).
    sale_items: i % 9 === 0 ? [] : [
      { line_no: 1, product_id: `P${i % 13}`, product_name: `Item ${i % 13}`, quantity: 1 + (i % 4), rate: 10 + (i % 7) },
      { line_no: 2, product_id: `P${i % 5}`, product_name: `Item ${i % 5}`, quantity: 2, rate: 25 },
    ],
  };
});

function client(pg) {
  return createClient('https://x.supabase.co', 'anon', { global: { fetch: pg.fetch }, auth: { persistSession: false } });
}

describe('top-selling read (Dashboard card)', () => {
  it.each([[null, null], ['2026-03-01', '2026-08-31'], ['2026-11-01', '2026-11-30']])('ranks exactly as the single ordered read did (%s..%s)', async (start, end) => {
    const pg = fakePostgrest({ sales });
    const res = await readTopSellingSales(client(pg), T, { start, end });
    expect(res.error).toBeNull();

    // What the old one-query read returned: same filters, ordered by date desc.
    const old = sales.filter((s) => !s.deleted_at && (!start || s.date >= start) && (!end || s.date <= end))
      .sort((a, b) => (a.date < b.date ? 1 : a.date > b.date ? -1 : 0));
    expect(res.data.map((s) => s.id).sort()).toEqual(old.map((s) => s.id).sort());
    for (const by of ['value', 'quantity']) {
      expect(rankTopSelling(hydrateSales(res.data), { by, limit: 10 }))
        .toEqual(rankTopSelling(hydrateSales(old), { by, limit: 10 }));
    }
    // Nothing asked Postgres to sort the wide rows.
    const wideSorted = pg.requests.filter((r) => /items/.test(r.params.select || '') && r.params.order);
    expect(wideSorted).toEqual([]);
    // Same order the server gave: date desc.
    const dates = res.data.map((s) => s.date);
    expect(dates).toEqual(dates.slice().sort().reverse());
    // First request: the rows themselves, unordered, at most 251.
    expect(pg.requests[0].params.limit).toBe('251');
    expect(pg.requests[0].params.order).toBeUndefined();
    if (start) expect(pg.requests[0].entries).toEqual(expect.arrayContaining([['date', `gte.${start}`], ['date', `lte.${end}`]]));
    if (old.length <= 250) {
      // A small period: that was everything. One request, as before.
      expect(pg.requests).toHaveLength(1);
    } else {
      const idReq = pg.requests.find((r) => r.params.select === 'id');
      expect(idReq.params.order).toBe('date.desc');
      if (start) expect(idReq.entries).toEqual(expect.arrayContaining([['date', `gte.${start}`], ['date', `lte.${end}`]]));
    }
  });
});
