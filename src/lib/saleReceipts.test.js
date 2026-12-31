import { describe, it, expect } from 'vitest';
import { readSaleReceipts } from './saleReceipts';

/** A server that answers late, and says how many requests it had at the same time. */
function server({ failOn = 0 } = {}) {
  const seen = { asked: 0, now: 0, most: 0, ids: [], columns: '' };
  const from = () => {
    let ids = [];
    const q = {
      select: (c) => { seen.columns = c; return q; }, eq: () => q, order: () => q, in: (_c, v) => { ids = v; return q; },
      range: async () => {
        const n = ++seen.asked; seen.now += 1; seen.most = Math.max(seen.most, seen.now); seen.ids.push(...ids);
        await new Promise((r) => { setTimeout(r, (n % 3) * 2); });
        seen.now -= 1;
        return n === failOn ? { data: null, error: new Error('no answer') } : { data: ids.map((id) => ({ id: `A-${id}`, ref_id: id })), error: null };
      },
    };
    return q;
  };
  return { seen, client: { from } };
}
const ids = Array.from({ length: 3000 }, (_, i) => `00000000-0000-4000-8000-${String(i).padStart(12, '0')}`);

describe('the cash book rows of many bills', () => {
  it('every bill once, in the order asked, four requests at a time', async () => {
    const { seen, client } = server();
    const rows = await readSaleReceipts(client, 'T1', ids);
    expect(rows.map((r) => r.ref_id)).toEqual(ids);
    expect(seen.ids).toHaveLength(3000);
    expect([seen.asked, seen.most]).toEqual([22, 4]);
  });

  it('one request without an answer: no rows at all, and no more are sent', async () => {
    const { seen, client } = server({ failOn: 6 });
    await expect(readSaleReceipts(client, 'T1', ids)).rejects.toThrow('no answer');
    const sent = seen.asked;
    await new Promise((r) => { setTimeout(r, 30); });
    expect(seen.asked).toBe(sent);
    expect(sent).toBeLessThan(12);
  });

  it('which way the money went is read: a collection taken back is OUT', async () => {
    const { seen, client } = server();
    await readSaleReceipts(client, 'T1', ids.slice(0, 1));
    expect(seen.columns.split(', ')).toContain('direction');
  });

  it('no bills: nothing is asked', async () => {
    const { seen, client } = server();
    expect([await readSaleReceipts(client, 'T1', []), seen.asked]).toEqual([[], 0]);
  });
});
