import { describe, it, expect } from 'vitest';
import { createClient } from '@supabase/supabase-js';
import { readStockFor, mergeStock } from './stockRefresh.js';
import { fakePostgrest } from './fakePostgrest.testutil.js';

const A = 'shop-a';
const products = Array.from({ length: 3000 }, (_, i) => ({ id: `P${i}`, tenant_id: A, name: `Item ${i}`, stock: '10' }));
const balances = products.map((p) => ({ id: `B-${p.id}`, tenant_id: A, product_id: p.id, location_id: 'MAIN', quantity: '10' }));

describe('stock after a sale', () => {
  it('two requests for just the sold products, never the catalogue', async () => {
    const pg = fakePostgrest({ products, inventory_balances: balances });
    pg.upsert('products', { id: 'P5', stock: '7' });
    pg.upsert('inventory_balances', { id: 'B-P5', quantity: '7' });
    const client = createClient('https://x.supabase.co', 'anon', { global: { fetch: pg.fetch }, auth: { persistSession: false } });
    const res = await readStockFor({ client, tenantId: A, productIds: ['P5', 'P9', 'P5', null] });
    expect(pg.requests).toHaveLength(2);
    expect(pg.requests.map((r) => r.params.id || r.params.product_id).sort()).toEqual(['in.(P5,P9)', 'in.(P5,P9)']);
    expect(pg.requests.every((r) => r.params.tenant_id === `eq.${A}`)).toBe(true);
    const merged = mergeStock({ products: products.slice(0, 20), balances: balances.slice(0, 20) }, res, {
      normProduct: (p) => ({ ...p, stock: Number(p.stock) }), normBalance: (b) => ({ ...b, quantity: Number(b.quantity) }),
    });
    expect(merged.products.find((p) => p.id === 'P5').stock).toBe(7);
    expect(merged.products).toHaveLength(20);
    expect(merged.balances.filter((b) => b.product_id === 'P5')).toEqual([expect.objectContaining({ quantity: 7 })]);
    expect(merged.balances).toHaveLength(20);
  });

  it("refuses another shop's rows and drops a product deleted meanwhile", async () => {
    const merged = mergeStock({ products: [{ id: 'P1' }, { id: 'P2' }], balances: [] }, {
      ids: ['P1', 'P2'], products: [{ id: 'P1', tenant_id: A, deleted_at: 'x' }, { id: 'P2', tenant_id: A, stock: 3 }], balances: [],
    });
    expect(merged.products).toEqual([{ id: 'P2', tenant_id: A, stock: 3 }]);
    const pg = fakePostgrest({ products: [{ id: 'P1', tenant_id: 'shop-b' }] });
    pg.opts.ignoreTenantFilter = true;
    const client = createClient('https://x.supabase.co', 'anon', { global: { fetch: pg.fetch }, auth: { persistSession: false } });
    expect((await readStockFor({ client, tenantId: A, productIds: ['P1'] })).products).toEqual([]);
  });

  it('nothing sold, nothing read', async () => {
    const pg = fakePostgrest({});
    const client = createClient('https://x.supabase.co', 'anon', { global: { fetch: pg.fetch }, auth: { persistSession: false } });
    await readStockFor({ client, tenantId: A, productIds: [] });
    expect(pg.requests).toHaveLength(0);
  });
});
