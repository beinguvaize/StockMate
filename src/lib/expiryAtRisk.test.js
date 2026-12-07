import { describe, it, expect, beforeEach, vi } from 'vitest';

vi.mock('./supabase', () => ({ supabase: {} }));
const { summariseExpiry, expiryDates, fetchExpiryAtRisk, expirySnapshot, resetExpiryStore } = await import('./expiryAtRisk');

/**
 * The bell and the Dashboard's expiry card now read one answer. These tests
 * pin that the counts each used to work out on its own come out the same from
 * it, and that the two readers share one request.
 */

const NOW = Date.parse('2026-11-29T06:30:00Z');
const { today, in30 } = expiryDates(NOW);

// Batches around both edges: before today, today, in 30 days, day 31, no stock,
// no expiry date, and a NULL cost.
const batches = [
  { id: 'b1', expiry_date: '2026-10-01', qty_remaining: 3, unit_cost: 10 },
  { id: 'b2', expiry_date: '2026-11-28', qty_remaining: 1, unit_cost: 25 },
  { id: 'b3', expiry_date: today, qty_remaining: 2, unit_cost: 5 },
  { id: 'b4', expiry_date: '2026-12-10', qty_remaining: 4, unit_cost: null },
  { id: 'b5', expiry_date: in30, qty_remaining: 1, unit_cost: 100 },
  { id: 'b6', expiry_date: '2026-12-30', qty_remaining: 9, unit_cost: 1 },   // day 31: out
  { id: 'b7', expiry_date: '2026-11-01', qty_remaining: 0, unit_cost: 1 },    // sold out
  { id: 'b8', expiry_date: null, qty_remaining: 5, unit_cost: 1 },            // undated
];

// The server's filter (both old readers used the same one).
const atRisk = (rows, upTo) => rows.filter((b) => b.expiry_date != null && Number(b.qty_remaining) > 0 && b.expiry_date <= upTo);

describe('one read, the same counts for the bell and the card', () => {
  it('equal to what each reader used to count', () => {
    const rows = atRisk(batches, in30);
    // The bell's old answer: two exact counts (head reads).
    const bellAtRisk = atRisk(batches, in30).length;
    const bellExpired = batches.filter((b) => b.expiry_date != null && Number(b.qty_remaining) > 0 && b.expiry_date < today).length;
    const bell = { expired: bellExpired, soon: Math.max(0, bellAtRisk - bellExpired) };
    // The card's old answer: from the rows.
    const cardExpired = rows.filter((b) => b.expiry_date < today).length;
    const card = { expired: cardExpired, soon: rows.length - cardExpired, value: rows.reduce((s, b) => s + Number(b.qty_remaining) * Number(b.unit_cost || 0), 0) };

    const shared = summariseExpiry(rows, today);
    expect({ expired: shared.expired, soon: shared.soon }).toEqual(bell);
    expect({ expired: shared.expired, soon: shared.soon, value: shared.value }).toEqual(card);
    expect(shared).toEqual({ total: 5, expired: 2, soon: 3, value: 30 + 25 + 10 + 0 + 100 });
  });

  it('nothing at risk: zero, which hides the card', () => {
    expect(summariseExpiry([], today)).toEqual({ total: 0, expired: 0, soon: 0, value: 0 });
  });
});

// A client that answers like PostgREST: filters, then the range asked for.
function fakeClient(rows) {
  const calls = [];
  const client = {
    from(table) {
      const q = { table, filters: [], range: null };
      calls.push(q);
      const b = {
        select() { return b; },
        eq(c, v) { q.filters.push((r) => r[c] === v); return b; },
        not(c) { q.filters.push((r) => r[c] != null); return b; },
        gt(c, v) { q.filters.push((r) => Number(r[c]) > v); return b; },
        lte(c, v) { q.filters.push((r) => r[c] <= v); return b; },
        order() { return b; },
        range(from, to) {
          q.range = [from, to];
          const hit = rows.filter((r) => q.filters.every((f) => f(r)));
          return Promise.resolve({ data: hit.slice(from, to + 1), error: null });
        },
      };
      return b;
    },
  };
  return { client, calls };
}

describe('fetchExpiryAtRisk', () => {
  beforeEach(() => resetExpiryStore());

  it('two readers asking together share one read', async () => {
    const { client, calls } = fakeClient(batches.map((b) => ({ ...b, tenant_id: 't1' })));
    const [a, b] = await Promise.all([
      fetchExpiryAtRisk('t1', { client, now: NOW }),
      fetchExpiryAtRisk('t1', { client, now: NOW }),
    ]);
    expect(calls).toHaveLength(1);
    expect(a).toBe(b);
    expect(a.total).toBe(5);
    expect(expirySnapshot('t1').data).toEqual(a);
  });

  it('reads every page: past 1,000 batches the counts stay exact', async () => {
    const many = Array.from({ length: 2345 }, (_, i) => ({ id: `x${i}`, tenant_id: 't1', expiry_date: i % 3 ? '2026-12-01' : '2026-11-01', qty_remaining: 1, unit_cost: 2 }));
    const { client, calls } = fakeClient(many);
    const out = await fetchExpiryAtRisk('t1', { client, now: NOW });
    expect(calls.length).toBe(3);
    expect(out.total).toBe(2345);
    expect(out.expired).toBe(782);
  });

  it('a failed read keeps the last answer and says why', async () => {
    const { client } = fakeClient(batches.map((b) => ({ ...b, tenant_id: 't1' })));
    await fetchExpiryAtRisk('t1', { client, now: NOW });
    const broken = { from: () => ({ select() { return this; }, eq() { return this; }, not() { return this; }, gt() { return this; }, lte() { return this; }, order() { return this; }, range: () => Promise.resolve({ data: null, error: { message: 'timeout' } }) }) };
    const spy = vi.spyOn(console, 'error').mockImplementation(() => {});
    await fetchExpiryAtRisk('t1', { client: broken, now: NOW });
    spy.mockRestore();
    const s = expirySnapshot('t1');
    expect(s.error).toBe('timeout');
    expect(s.data.total).toBe(5);
  });
});
