import { describe, it, expect } from 'vitest';
import { readFileSync } from 'fs';
import { join } from 'path';

/**
 * A sale's discount is saved in the same server call as the sale.
 * ==========================================================================
 *
 * placeSale used to save the bill through process_sale, then send a second
 * UPDATE sales SET discount. When that second write failed online it was only
 * logged, and the screen still said the sale saved -- a swallowed write
 * error. process_sale already takes p_discount and stores
 * ROUND(COALESCE(p_discount, 0), 2) in sales.discount in the same INSERT, so
 * the second write was redundant; it is gone.
 *
 * Read from the source: rendering useSales needs the whole app shell, and the
 * point here is that no second discount write exists to fail.
 */

const SRC = readFileSync(join(process.cwd(), 'src', 'hooks', 'useSales.js'), 'utf8');
const placeSale = (() => {
  const a = SRC.indexOf('placeSale: async');
  const b = SRC.indexOf('dispatchSale: async', a);
  expect(a).toBeGreaterThan(-1);
  expect(b).toBeGreaterThan(a);
  return SRC.slice(a, b);
})();

describe('placeSale saves the discount with the sale', () => {
  it('sends the discount to process_sale', () => {
    expect(placeSale).toMatch(/p_discount:\s*Number\(sale\.discount\)\s*\|\|\s*0/);
  });

  it('does not write the discount again on the online path', () => {
    // The online path is everything after the queued / unconfirmed /
    // rejected answers of sendSale.
    const online = placeSale.slice(placeSale.indexOf("out.kind === 'rejected'"));
    expect(online).not.toMatch(/restUpdate\(\s*'sales'/);
    expect(online).not.toMatch(/discount persist/);
  });

  it('process_sale stores p_discount in sales.discount (server contract)', () => {
    const sql = readFileSync(join(process.cwd(), 'supabase', 'migrations', '20270120_device_bill_series.sql'), 'utf8');
    expect(sql).toMatch(/p_discount numeric DEFAULT 0/);
    expect(sql).toMatch(/location_id, discount, sold_at/);
    expect(sql).toMatch(/ROUND\(COALESCE\(p_discount, 0\), 2\)/);
  });
});
