import { describe, it, expect } from 'vitest';
import { createClient } from '@supabase/supabase-js';
import { fakePostgrest } from './fakePostgrest.testutil.js';
import { fetchIdsThenRows, chunkIdsForUrl, MAX_IDS_PER_BATCH, ID_URL_BUDGET } from './fetchIdsThenRows.js';

const T = 'shop-a';
const rows = (n, idOf = (i) => `SAL-${i}`) => Array.from({ length: n }, (_, k) => ({
  id: idOf(k + 1), tenant_id: T, deleted_at: null,
  created_at: new Date(Date.parse('2026-11-01T00:00:00Z') + (k + 1) * 60_000).toISOString(),
  sale_items: [{ line_no: 1, product_name: 'Rice', quantity: 1, rate: 10 }],
}));

function setup(data, opts) {
  const pg = fakePostgrest({ sales: data }, opts);
  const client = createClient('https://x.supabase.co', 'anon', {
    global: { fetch: pg.fetch }, auth: { persistSession: false, autoRefreshToken: false },
  });
  const read = (extra = {}) => fetchIdsThenRows({
    listIds: () => client.from('sales').select('id').eq('tenant_id', T).is('deleted_at', null)
      .order('created_at', { ascending: false, nullsFirst: false }),
    readRows: (ids) => client.from('sales').select('*, sale_items(line_no)').eq('tenant_id', T)
      .is('deleted_at', null).in('id', ids),
    label: 'sales',
    ...extra,
  });
  return { pg, client, read };
}

describe('chunkIdsForUrl', () => {
  it('caps the count per batch', () => {
    const ids = Array.from({ length: 1000 }, (_, i) => `S${i}`);
    const b = chunkIdsForUrl(ids);
    expect(b.every((x) => x.length <= MAX_IDS_PER_BATCH)).toBe(true);
    expect(b.flat()).toEqual(ids);
  });

  it('caps the URL length: long ids make smaller batches', () => {
    const uuid = (i) => `0000000${i}`.slice(-8) + '-1111-2222-3333-444455556666';
    const ids = Array.from({ length: 1000 }, (_, i) => uuid(i));
    const b = chunkIdsForUrl(ids);
    for (const x of b) expect(encodeURIComponent(x.join(',')).length).toBeLessThanOrEqual(ID_URL_BUDGET);
    expect(b.length).toBeGreaterThan(1000 / MAX_IDS_PER_BATCH);
    expect(b.flat()).toEqual(ids);
  });

  it('nothing in, nothing out', () => {
    expect(chunkIdsForUrl([])).toEqual([]);
  });
});

describe('fetchIdsThenRows', () => {
  it('returns exactly what the single ordered read returned, in its order', async () => {
    const data = rows(1500);
    const { pg, read } = setup(data);
    const res = await read();
    expect(res.error).toBeNull();
    expect(res.complete).toBe(true);
    // Newest first, every row, each with its nested lines.
    expect(res.data.map((r) => r.id)).toEqual(data.map((r) => r.id).reverse());
    expect(res.data[0].sale_items).toHaveLength(1);
    // 2 ordered id pages (PostgREST's 1000-row cap) + 6 row batches of <= 250.
    expect(pg.requests.filter((r) => r.params.select === 'id' && r.params.order)).toHaveLength(2);
    const batches = pg.requests.filter((r) => (r.params.id || '').startsWith('in.'));
    expect(batches).toHaveLength(6);
    expect(batches.every((r) => !r.params.order)).toBe(true);
  });

  it('ids shaped like real ones (generateRef, legacy uuids) are found', async () => {
    const data = rows(5, (i) => (i % 2 ? `SAL-ABCDEFGHJKLM-${i}XYZ12` : `0000000${i}-1111-2222-3333-444455556666`));
    const { read } = setup(data);
    const res = await read();
    expect(res.data.map((r) => r.id).sort()).toEqual(data.map((r) => r.id).sort());
  });

  it('a row deleted between the two steps is simply absent', async () => {
    const data = rows(10);
    const { pg, read } = setup(data);
    const release = pg.hold((r) => r.params.select === 'id');
    const p = read();
    await new Promise((r) => setTimeout(r, 0));
    pg.upsert('sales', { id: 'SAL-4', deleted_at: '2026-11-29T00:00:00Z' });
    release();
    const res = await p;
    expect(res.data.map((r) => r.id)).not.toContain('SAL-4');
    expect(res.data).toHaveLength(9);
  });

  it('an empty list costs one request', async () => {
    const { pg, read } = setup([]);
    const res = await read();
    expect(res).toEqual({ data: [], error: null, complete: true });
    expect(pg.requests).toHaveLength(1);
  });

  it('a failed id read is an error, not an empty list', async () => {
    const res = await fetchIdsThenRows({
      listIds: () => ({ range: async () => ({ data: null, error: { message: 'boom' } }) }),
      readRows: () => { throw new Error('must not be called'); },
    });
    expect(res.error).toEqual({ message: 'boom' });
    expect(res.complete).toBe(false);
  });

  it('a failed batch is an error (with what did arrive), never a silently short list', async () => {
    const ids = Array.from({ length: 600 }, (_, i) => ({ id: `S${i}` }));
    let call = 0;
    const res = await fetchIdsThenRows({
      listIds: () => ({ range: async () => ({ data: ids, error: null }) }),
      readRows: async (batch) => {
        call += 1;
        if (call === 2) return { data: null, error: { message: 'timeout' } };
        return { data: batch.map((id) => ({ id })), error: null };
      },
      concurrency: 1,
    });
    expect(res.error).toEqual({ message: 'timeout' });
    expect(res.complete).toBe(false);
    expect(res.data.length).toBeGreaterThan(0);
    expect(res.data.length).toBeLessThan(600);
  });

  it('keeps no more than `concurrency` batches in flight', async () => {
    const ids = Array.from({ length: 2000 }, (_, i) => ({ id: `S${i}` }));
    let inFlight = 0; let peak = 0;
    const res = await fetchIdsThenRows({
      listIds: () => ({ range: async (from, to) => ({ data: ids.slice(from, to + 1), error: null }) }),
      readRows: async (batch) => {
        inFlight += 1; peak = Math.max(peak, inFlight);
        await new Promise((r) => setTimeout(r, 1));
        inFlight -= 1;
        return { data: batch.map((id) => ({ id })), error: null };
      },
      concurrency: 3,
    });
    expect(res.data).toHaveLength(2000);
    expect(peak).toBe(3);
  });

  describe('the small path', () => {
    const small = (client, limit) => ({
      limit,
      read: (n) => client.from('sales').select('*, sale_items(line_no)').eq('tenant_id', T).is('deleted_at', null).limit(n),
      compare: (a, b) => (a.created_at < b.created_at ? 1 : -1),
    });

    it('a list within the limit is one unordered request, put in order here', async () => {
      const data = rows(40);
      const { pg, client, read } = setup(data);
      const res = await read({ small: small(client, 250) });
      expect(pg.requests).toHaveLength(1);
      expect(pg.requests[0].params.order).toBeUndefined();
      expect(pg.requests[0].params.limit).toBe('251');
      expect(res.data.map((r) => r.id)).toEqual(data.map((r) => r.id).reverse());
      expect(res.complete).toBe(true);
    });

    it('exactly the limit still fits; one more falls through to ids-first', async () => {
      const a = setup(rows(250));
      expect((await a.read({ small: small(a.client, 250) })).data).toHaveLength(250);
      expect(a.pg.requests).toHaveLength(1);
      const b = setup(rows(251));
      const res = await b.read({ small: small(b.client, 250) });
      expect(res.data.map((r) => r.id)).toEqual(rows(251).map((r) => r.id).reverse());
      // probe + 1 id page + 2 row batches
      expect(b.pg.requests).toHaveLength(4);
    });

    it('a failed probe is an error', async () => {
      const res = await fetchIdsThenRows({
        small: { limit: 10, read: async () => ({ data: null, error: { message: 'down' } }), compare: () => 0 },
        listIds: () => { throw new Error('must not be called'); },
        readRows: () => { throw new Error('must not be called'); },
      });
      expect(res).toEqual({ data: [], error: { message: 'down' }, complete: false });
    });
  });
});
