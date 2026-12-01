import { describe, it, expect, vi } from 'vitest';
import { readLastBuyRates, lastBuyByProduct } from './lastBuyRates';

/** Inventory's last purchase rate: newest batch per product, every page. */

function fakeClient(rows) {
  const calls = [];
  const client = {
    from() {
      const q = { orders: [] };
      calls.push(q);
      const b = {
        select() { return b; },
        eq() { return b; },
        order(col, opts) { q.orders.push([col, opts?.ascending !== false]); return b; },
        range(from, to) { return Promise.resolve({ data: rows.slice(from, to + 1), error: null }); },
      };
      return b;
    },
  };
  return { client, calls };
}

describe('last purchase rate', () => {
  it('first row per product wins (rows arrive newest first)', () => {
    expect(lastBuyByProduct([
      { product_id: 'p1', unit_cost: '12' }, { product_id: 'p2', unit_cost: 5 }, { product_id: 'p1', unit_cost: 9 },
    ])).toEqual({ p1: 12, p2: 5 });
  });

  it('reads past 1,000 batches: a product whose newest batch is on page 3 still has a rate', async () => {
    const rows = Array.from({ length: 2400 }, (_, i) => ({ product_id: i < 2300 ? `p${i % 50}` : 'late', unit_cost: i }));
    const { client, calls } = fakeClient(rows);
    const m = await readLastBuyRates(client, 't1');
    expect(calls).toHaveLength(3);
    expect(m.late).toBe(2300);
    expect(m.p0).toBe(0);
    // received_date newest first, then id so pages cannot overlap.
    expect(calls[0].orders).toEqual([['received_date', false], ['id', true]]);
  });

  it('a failed read returns null (the page keeps what it had) and is logged', async () => {
    const client = { from: () => ({ select() { return this; }, eq() { return this; }, order() { return this; }, range: () => Promise.resolve({ data: null, error: { message: 'boom' } }) }) };
    const spy = vi.spyOn(console, 'error').mockImplementation(() => {});
    expect(await readLastBuyRates(client, 't1')).toBeNull();
    expect(spy).toHaveBeenCalled();
    spy.mockRestore();
  });
});
