import { describe, it, expect, vi } from 'vitest';
import { readFileSync } from 'fs';
import { billIdsToCheck, readVoidedBillIds } from './voidedBills';

/** A stand-in for the client: remembers what was asked, answers with `rows`. */
const client = (answer) => {
  const asked = [];
  return {
    asked,
    from: (table) => ({
      select: (cols) => {
        const q = { table, cols, eq: [] };
        const chain = {
          eq: (c, v) => { q.eq.push([c, v]); return chain; },
          in: async (c, v) => { q.in = [c, v]; asked.push(q); return answer(v); },
        };
        return chain;
      },
    }),
  };
};

describe('bills the day\'s cash rows point to, that are not the day\'s own', () => {
  it('asks only for bills not already read, each once', () => {
    const rows = [{ ref_id: 'A' }, { ref_id: 'B' }, { ref_id: 'B' }, { ref_id: null }];
    expect(billIdsToCheck(rows, [{ id: 'A' }])).toEqual(['B']);
  });
  it('one read for the shop\'s voided ones among them, nothing else selected', async () => {
    const c = client(() => ({ data: [{ id: 'B' }] }));
    expect(await readVoidedBillIds(c, 't1', ['B', 'C'])).toEqual(['B']);
    expect(c.asked).toEqual([{ table: 'sales', cols: 'id, tenant_id, paymentStatus', eq: [['tenant_id', 't1'], ['paymentStatus', 'VOIDED']], in: ['id', ['B', 'C']] }]);
  });
  it('no read when there is nothing to ask; a long list goes in hundreds', async () => {
    const c = client(() => ({ data: [] }));
    await readVoidedBillIds(c, 't1', []);
    expect(c.asked).toHaveLength(0);
    await readVoidedBillIds(c, 't1', Array.from({ length: 250 }, (_, i) => `S${i}`));
    expect(c.asked.map((q) => q.in[1].length)).toEqual([100, 100, 50]);
  });
  it('a read that fails marks nothing', async () => {
    vi.spyOn(console, 'warn').mockImplementation(() => {});
    expect(await readVoidedBillIds(client(() => ({ error: { message: 'no' } })), 't1', ['B'])).toEqual([]);
    expect(await readVoidedBillIds(client(() => { throw new Error('offline'); }), 't1', ['B'])).toEqual([]);
  });
  it('the Day Book reads it apart from the day\'s sales, never through the offline cache', () => {
    const hook = readFileSync('src/hooks/useDayBookData.js', 'utf8');
    expect(hook).toMatch(/readVoidedBillIds\(supabase, tenantId, billIdsToCheck\(day\.saleReceipts, day\.sales\)\)/);
    expect(hook).not.toMatch(/fetchWithCache\([^\n]*VOIDED/);
  });
});
