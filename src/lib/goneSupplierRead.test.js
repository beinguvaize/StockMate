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
});
