import { describe, it, expect, vi, afterEach } from 'vitest';
import { createClient } from '@supabase/supabase-js';
import { fetchAllPages } from './fetchAllPages.js';
import { fetchIdsThenRows } from './fetchIdsThenRows.js';
import { listRead, onListRead } from './listAnswers.js';

let respond;
const client = createClient('https://x.supabase.co', 'anon', {
  auth: { persistSession: false, autoRefreshToken: false },
  global: { fetch: async (u) => { const [status, body] = respond(new URL(String(u?.url || u))); return new Response(JSON.stringify(body), { status }); } },
});
const whole = (table, select = '*') => client.from(table).select(select).is('deleted_at', null).eq('tenant_id', 'A').order('id');
const sales = () => fetchIdsThenRows({ listIds: () => whole('sales', 'id'), readRows: (ids) => client.from('sales').select('*').eq('tenant_id', 'A').in('id', ids) });
const idsOf = (key) => (listRead(key).ids ? [...listRead(key).ids] : null);
afterEach(() => vi.restoreAllMocks());

describe('what the server answered for a whole list', () => {
  it('two steps: out until both are in, and failed when the second fails', async () => {
    const seen = [];
    const off = onListRead(() => seen.push([listRead('sales|A').out, idsOf('sales|A')]));
    respond = () => [200, [{ id: 's1' }]];
    expect((await sales()).data).toEqual([{ id: 's1' }]);
    expect(seen).toEqual([[1, null], [0, ['s1']]]);
    respond = (u) => (u.searchParams.has('id') ? [500, { message: 'boom' }] : [200, [{ id: 's1' }]]);
    expect((await sales()).error).toBeTruthy();
    expect(listRead('sales|A')).toEqual({ out: 0, ok: false, ids: null });
    respond = () => [200, []];
    await sales();
    expect(idsOf('sales|A')).toEqual([]);
    off();
  });

  it('one step; a period or a search is not the whole list', async () => {
    respond = () => [200, [{ id: 'c1' }]];
    await fetchAllPages(() => whole('clients'));
    expect(idsOf('clients|A')).toEqual(['c1']);
    await fetchAllPages(() => whole('expenses').gte('date', '2026-12-01'));
    expect(listRead('expenses|A').ok).toBe(null);
  });

  it('a listener that throws never touches the read, and the others still hear', async () => {
    vi.spyOn(console, 'error').mockImplementation(() => {});
    const heard = vi.fn();
    const offs = [onListRead(() => { throw new Error('bad listener'); }), onListRead(heard)];
    respond = () => [200, [{ id: 'p1' }]];
    expect(await fetchAllPages(() => whole('products'))).toEqual({ data: [{ id: 'p1' }], error: null, complete: true });
    expect(heard).toHaveBeenCalledTimes(2);
    offs.forEach((off) => off());
  });

  it('a read that throws is over, and throws as before', async () => {
    const q = () => { const b = whole('users'); b.range = () => Object.assign(Promise.reject(new Error('gone')), { url: b.url }); return b; };
    await expect(fetchAllPages(q)).rejects.toThrow('gone');
    expect(listRead('users|A')).toEqual({ out: 0, ok: false, ids: null });
  });
});
