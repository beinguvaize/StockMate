import { readFileSync, readdirSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { join } from 'node:path';
import { describe, it, expect } from 'vitest';
import { vanSaleParams } from './vanSale';

/**
 * Bills that must stay WITHOUT the "GST after discount" mark.
 *
 * A return of a marked bill gives back price + GST in a shop whose prices are
 * before GST. A van sale and an appointment bill the bare price: no GST is
 * added on top, so marking them would refund more than the customer paid.
 */
const ROOT = fileURLToPath(new URL('../..', import.meta.url));
const read = (p) => readFileSync(join(ROOT, p), 'utf8');

describe('van sales and appointments are not marked', () => {
  it('web van sale', () => {
    const { params } = vanSaleParams({
      saleId: 'V1', clientId: null, items: [{ productId: 'P1', productName: 'A', quantity: 2, sellingPrice: 10 }],
      totalAmount: 20, paymentMethod: 'CASH', date: '2026-12-01', userId: 'U', tenantId: 'T', vehicleLocId: 'L', routeId: 'R',
    });
    expect(params).not.toHaveProperty('p_gst_after_discount');
    expect(params.p_total_amount).toBe(20); // 2 x 10, nothing added
  });

  it('phone van sale', () => {
    const src = read('mobile_app/lib/features/logistics/presentation/providers/driver_provider.dart');
    const call = src.slice(src.indexOf("rpc('process_sale'"), src.indexOf("'p_source_app':     'VAN'"));
    expect(call).toContain("'p_total_amount':   totalAmount");
    expect(call).not.toContain('p_gst_after_discount');
  });

  it('appointment bill (the newest complete_appointment)', () => {
    const files = readdirSync(join(ROOT, 'supabase/migrations')).filter((f) => f.endsWith('.sql')).sort();
    const last = files.map((f) => read(`supabase/migrations/${f}`))
      .filter((s) => /CREATE OR REPLACE FUNCTION public\.complete_appointment/i.test(s)).pop();
    const at = last.indexOf('process_sale(', last.search(/CREATE OR REPLACE FUNCTION public\.complete_appointment/i));
    const call = last.slice(at, last.indexOf(');', at));
    expect(call).toMatch(/p_total_amount\s*:?=>?\s*COALESCE\(a\.price, 0\)/);
    expect(call).not.toContain('p_gst_after_discount');
  });
});
