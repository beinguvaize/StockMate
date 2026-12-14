import { describe, it, expect, vi, beforeEach } from 'vitest';

vi.mock('../lib/supabase', () => ({ supabase: {} }));
const {
  fetchTillSummary, resetTillStores, resolveTillBill, readTillBills, readTillLookups,
} = await import('./useTillBills');

/**
 * A fake Supabase client that records every call. `rpc` answers from
 * `answers[fn]`; `from(table)` answers from `tables[table]` (a value or a
 * function of the recorded filters).
 */
function fakeClient({ answers = {}, tables = {} } = {}) {
  const calls = [];
  const client = {
    calls,
    rpc: vi.fn(async (fn, args, opts) => {
      calls.push({ rpc: fn, args, opts });
      const a = answers[fn];
      if (a instanceof Error) throw a;
      return typeof a === 'function' ? a(args) : (a || { data: null, error: null });
    }),
    from: (table) => {
      const q = { table, filters: [], select: null, opts: null };
      const chain = {
        select(cols, opts) { q.select = cols; q.opts = opts || null; return chain; },
        eq(c, v) { q.filters.push(['eq', c, v]); return chain; },
        in(c, v) { q.filters.push(['in', c, v]); return chain; },
        limit(n) { q.filters.push(['limit', n]); return chain; },
        then(res, rej) {
          calls.push({ from: table, ...q });
          const t = tables[table];
          const out = typeof t === 'function' ? t(q) : (t || { data: [], error: null });
          return Promise.resolve(out).then(res, rej);
        },
      };
      return chain;
    },
  };
  return client;
}

beforeEach(() => resetTillStores());

describe('does this shop have a till (menu check)', () => {
  it('a shop with till exceptions: one GET read, counts kept', async () => {
    const c = fakeClient({ answers: { till_exceptions_list: { data: { open_count: 8, refused_open: 2, items: [{ id: 'x' }] }, error: null } } });
    const s = await fetchTillSummary('t1', c);
    expect(s).toEqual({ hasTill: true, openCount: 8, refusedOpen: 2 });
    expect(c.calls).toHaveLength(1);
    expect(c.calls[0]).toMatchObject({ rpc: 'till_exceptions_list', args: { p_status: 'ALL', p_limit: 1 }, opts: { get: true } });
  });

  it('no exceptions but booked till bills: a till shop with nothing to show', async () => {
    const c = fakeClient({
      answers: { till_exceptions_list: { data: { open_count: 0, refused_open: 0, items: [] }, error: null } },
      tables: { till_sales: { data: [{ sale_id: 's1' }], error: null } },
    });
    expect(await fetchTillSummary('t1', c)).toEqual({ hasTill: true, openCount: 0, refusedOpen: 0 });
    expect(c.calls.map((x) => x.rpc || x.from)).toEqual(['till_exceptions_list', 'till_sales']);
    expect(c.calls[1].filters).toEqual([['eq', 'tenant_id', 't1'], ['limit', 1]]);
  });

  it('a shop with no till: two small reads, then nothing (and not asked again)', async () => {
    const c = fakeClient({
      answers: { till_exceptions_list: { data: { open_count: 0, refused_open: 0, items: [] }, error: null } },
      tables: { till_sales: { data: [], error: null } },
    });
    expect(await fetchTillSummary('t1', c)).toEqual({ hasTill: false, openCount: 0, refusedOpen: 0 });
    expect(c.calls).toHaveLength(2);
  });

  it('access denied by the server: no till shown, no second read', async () => {
    const c = fakeClient({ answers: { till_exceptions_list: { data: null, error: { code: '42501', message: 'Access denied' } } } });
    expect(await fetchTillSummary('t1', c)).toEqual({ hasTill: false, openCount: 0, refusedOpen: 0 });
    expect(c.calls).toHaveLength(1);
  });

  it('a failed read keeps no made-up answer', async () => {
    const c = fakeClient({ answers: { till_exceptions_list: { data: null, error: { code: '57014', message: 'timeout' } } } });
    expect(await fetchTillSummary('t1', c)).toBe(null);
  });

  it('no shop: no request', async () => {
    const c = fakeClient();
    expect(await fetchTillSummary(null, c)).toBe(null);
    expect(c.calls).toHaveLength(0);
  });
});

describe('the page read', () => {
  it('open filters read OPEN; Dealt with reads RESOLVED; counts for every pill', async () => {
    const c = fakeClient({
      answers: { till_exceptions_list: (args) => ({ data: { open_count: 8, refused_open: 2, items: args.p_status === 'OPEN' ? [{ id: 'a', kind: 'REFUSED', payload: { lines: [{ product_id: 'P1' }] } }] : [] }, error: null }) },
      tables: {
        till_bill_exceptions: { data: null, count: 31, error: null },
        products: { data: [{ id: 'P1', name: 'Item one' }], error: null },
      },
    });
    const r = await readTillBills('t1', { done: false }, c);
    expect(r.counts).toEqual({ open: 8, refused: 2, flagged: 6, done: 31 });
    expect(r.items).toHaveLength(1);
    expect(r.lookups.products).toEqual({ P1: 'Item one' });
    expect(c.calls[0]).toMatchObject({ rpc: 'till_exceptions_list', args: { p_status: 'OPEN' }, opts: { get: true } });
    const head = c.calls.find((x) => x.from === 'till_bill_exceptions');
    expect(head.opts).toEqual({ count: 'exact', head: true });
    expect(head.filters).toContainEqual(['eq', 'status', 'RESOLVED']);

    const c2 = fakeClient({ answers: { till_exceptions_list: { data: { open_count: 0, refused_open: 0, items: [] }, error: null } } });
    await readTillBills('t1', { done: true }, c2);
    expect(c2.calls[0].args.p_status).toBe('RESOLVED');
  });

  it('a refused list read throws the server reason (the page shows it)', async () => {
    const c = fakeClient({ answers: { till_exceptions_list: { data: null, error: { message: 'Access denied', code: '42501' } } } });
    await expect(readTillBills('t1', {}, c)).rejects.toMatchObject({ message: 'Access denied' });
  });

  it('lookups ask nothing when the rows carry no ids, and a failed lookup leaves the name out', async () => {
    const none = fakeClient();
    await readTillLookups('t1', [], none);
    expect(none.calls).toHaveLength(0);
    const bad = fakeClient({ tables: { clients: { data: null, error: { message: 'boom' } } } });
    const lk = await readTillLookups('t1', [{ kind: 'CREDIT_LIMIT_PASSED', detail: { customer_id: 'c1' } }], bad);
    expect(lk.clients).toEqual({});
  });
});

describe('set aside / mark as seen', () => {
  it('success: one till_exception_resolve call with the note trimmed', async () => {
    const c = fakeClient({ answers: { till_exception_resolve: { data: { ok: true, duplicate: false }, error: null } } });
    expect(await resolveTillBill('id1', '  customer left  ', c)).toEqual({ ok: true, error: null, duplicate: false });
    expect(c.calls[0]).toMatchObject({ rpc: 'till_exception_resolve', args: { p_id: 'id1', p_note: 'customer left' } });
    expect(c.calls[0].opts).toBeUndefined();    // a write: POST, not GET
  });
  it('no note sends null (optional)', async () => {
    const c = fakeClient({ answers: { till_exception_resolve: { data: { ok: true }, error: null } } });
    await resolveTillBill('id1', '   ', c);
    expect(c.calls[0].args.p_note).toBe(null);
  });
  it('server refusal: the reason comes back, nothing hidden', async () => {
    const err = { code: 'P0002', message: 'TILL_EXCEPTION_UNKNOWN: no such till exception in this shop' };
    const c = fakeClient({ answers: { till_exception_resolve: { data: null, error: err } } });
    expect(await resolveTillBill('id1', null, c)).toEqual({ ok: false, error: err });
  });
  it('no answer: returned, not thrown', async () => {
    const c = fakeClient({ answers: { till_exception_resolve: new TypeError('Failed to fetch') } });
    const r = await resolveTillBill('id1', null, c);
    expect(r.ok).toBe(false);
    expect(r.error.message).toBe('Failed to fetch');
  });
});
