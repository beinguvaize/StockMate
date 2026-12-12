import { describe, it, expect } from 'vitest';
import { readFileSync, existsSync } from 'fs';
import { join } from 'path';

/**
 * Un-void puts back the automatic invoice's earlier status (20270179).
 * ==========================================================================
 *
 * 20270178 always wrote DRAFT on un-void, so an ISSUED or PAID automatic
 * invoice came back as DRAFT. The behaviour is proven on DEV by
 * supabase/tests/unvoid_status_edit_discount_test.sql (a1-a6, r1-r2). This
 * pins the shape the shop restore relies on.
 */

const FILE = join(process.cwd(), 'supabase', 'migrations', '20270179_unvoid_restores_invoice_status_edit_sale_discount.sql');
const sql = existsSync(FILE) ? readFileSync(FILE, 'utf8') : '';
const fn = (() => {
  const a = sql.indexOf('CREATE OR REPLACE FUNCTION public.tg_sales_invoice_follows_bill');
  return a < 0 ? '' : sql.slice(a, sql.indexOf('$$;', a));
})();

describe('20270179 un-void restores the invoice status', () => {
  it('exists', () => {
    expect(existsSync(FILE)).toBe(true);
    expect(fn.length).toBeGreaterThan(0);
  });

  it('the remembered status is a NULLABLE column with no default (an older backup restores)', () => {
    expect(sql).toMatch(/ALTER TABLE public\.invoices ADD COLUMN IF NOT EXISTS status_before_cancel text;/);
    expect(sql).not.toMatch(/status_before_cancel text (NOT NULL|DEFAULT)/i);
  });

  it('void remembers the status it had', () => {
    expect(fn).toMatch(/SET status_before_cancel = status,\s+status = 'CANCELLED'/);
  });

  it('un-void puts it back, DRAFT when nothing was remembered, and forgets it', () => {
    expect(fn).toMatch(/COALESCE\(status_before_cancel, 'DRAFT'\)/);
    expect(fn).toMatch(/status_before_cancel = NULL/);
    expect(fn).not.toMatch(/SET status = 'DRAFT'/);
  });

  it('still stands aside during a restore, before any write', () => {
    const guard = fn.indexOf('IF public.is_restoring() THEN');
    expect(guard).toBeGreaterThan(-1);
    expect(guard).toBeLessThan(fn.indexOf('UPDATE public.invoices'));
  });

  it('touches only the automatic invoice on void / un-void', () => {
    const voidPart = fn.slice(fn.indexOf('IF NEW.voided_at IS NOT NULL'), fn.indexOf('v_paid  :='));
    const ids = voidPart.match(/AND id = 'INV-' \|\| NEW\.id/g) || [];
    expect(ids.length).toBe(2);
    expect(voidPart).not.toMatch(/sale_id = NEW\.id/);
  });

  it('carries a rollback note', () => {
    expect(sql).toMatch(/ROLLBACK:[\s\S]*DROP COLUMN status_before_cancel/);
  });
});
