import { describe, it, expect } from 'vitest';
import { createClient } from '@supabase/supabase-js';
import { fakePostgrest } from './fakePostgrest.testutil.js';
import { readGoneSupplierBills } from './goneSupplierRead';
import { decoratedSupplierBills, goneSupplierBills } from './supplierView';

const T = 'shop-a';
const TODAY = '2026-11-29';
const sup = (id, name, deleted_at = null) => ({ id, tenant_id: T, name, deleted_at });
const bill = (id, supplier_id, supplier_name, total, paid, over = {}) => ({ id, tenant_id: T, supplier_id, supplier_name, total_amount: total, paid_amount: paid, date: '2026-11-03', deleted_at: null, ...over });
const read = (suppliers, purchases) => {
  const pg = fakePostgrest({ suppliers, purchases }, {});
  return { pg, run: () => readGoneSupplierBills(createClient('https://fake.supabase.co', 'anon', { global: { fetch: pg.fetch } }), T, TODAY) };
};

describe('the Dashboard reads only the bills no listed supplier holds, and uses the Suppliers page rule', () => {
  const suppliers = [sup('a', 'Old Name', '2026-11-01'), sup('b', 'Listed')];
  const purchases = [
    bill('g1', 'a', 'Old Name', 1000, 400), bill('g2', 'a', 'Old Name', 50, 50), bill('g3', null, 'Typed Name', 30, 0),
    bill('g4', 'b', 'Listed', 5, 0), bill('g5', null, 'Listed', 8, 0), bill('g6', 'a', 'Old Name', 7, 0, { deleted_at: 'x' }), bill('g7', null, null, 9, 0),
  ];

  it('gives what the page gives from every bill', async () => {
    const listed = suppliers.filter((s) => !s.deleted_at);
    const all = goneSupplierBills(decoratedSupplierBills({ suppliers: listed, purchases: purchases.filter((p) => !p.deleted_at), today: TODAY }), listed);
    const { run, pg } = read(suppliers, purchases);
    expect(await run()).toEqual(all);
    expect(all).toEqual([{ name: 'Old Name', count: 1, unpaid: 600 }, { name: 'Typed Name', count: 1, unpaid: 30 }]);
    // The listed supplier's own bills are not fetched.
    expect(pg.requests.filter((r) => r.table === 'purchases')).toHaveLength(1);
    expect(pg.requests.find((r) => r.table === 'purchases').url).toContain('supplier_id');
  });

  it('a failed read throws: no notice is made up', async () => {
    const client = { from: () => { const b = { select: () => b, eq: () => b, order: () => b, range: () => b, is: () => b, or: () => b, then: (r, j) => Promise.resolve({ data: null, error: { message: 'down' } }).then(r, j) }; return b; } };
    await expect(readGoneSupplierBills(client, T, TODAY)).rejects.toThrow('down');
  });

  describe('400 removed suppliers', () => {
    const uuid = (i) => `00000000-0000-4000-8000-${String(i).padStart(12, '0')}`;
    const many = Array.from({ length: 400 }, (_, i) => sup(uuid(i), `Gone ${i}`, '2026-11-01'));
    const owed = [...many.map((s, i) => bill(`p${String(i).padStart(4, '0')}`, s.id, s.name, 10, 0)), bill('z', null, 'Typed Name', 30, 0)];

    it('asks in groups with short addresses and counts every bill once', async () => {
      const { run, pg } = read(many, owed);
      const gone = await run();
      expect(gone).toHaveLength(401);
      expect(gone.reduce((t, g) => t + g.unpaid, 0)).toBe(4030);
      const asked = pg.requests.filter((r) => r.table === 'purchases');
      expect(asked).toHaveLength(4);
      for (const r of asked) expect(r.url.length).toBeLessThan(6000);
    });

    it('a group that fails throws: no part of the note', async () => {
      const pg = fakePostgrest({ suppliers: many, purchases: owed }, {});
      // The last group is refused; the ones before it answer.
      const fetch = (url, init) => (decodeURIComponent(String(url)).includes(uuid(399)) && String(url).includes('/purchases')
        ? Promise.resolve(new Response('{"message":"down"}', { status: 500, headers: { 'content-type': 'application/json' } }))
        : pg.fetch(url, init));
      const run = () => readGoneSupplierBills(createClient('https://fake.supabase.co', 'anon', { global: { fetch } }), T, TODAY);
      await expect(run()).rejects.toThrow('down');
    });
  });
});
