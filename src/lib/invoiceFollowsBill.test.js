import { describe, it, expect } from 'vitest';
import { readFileSync, existsSync } from 'fs';
import { join } from 'path';

/**
 * A bill's invoice follows the bill (20270178).
 * ==========================================================================
 *
 * The behaviour is proven against a real database by
 * supabase/tests/invoice_follows_bill_test.sql (run on DEV). This pins the
 * shape the shop restore and the books rely on: the trigger stands aside
 * while a restore runs, fires only on a paid / status / void change, and
 * writes invoices and nothing else.
 */

const FILE = join(process.cwd(), 'supabase', 'migrations', '20270178_invoice_follows_bill.sql');

describe('20270178 invoice follows bill', () => {
  it('exists', () => {
    expect(existsSync(FILE)).toBe(true);
  });

  const sql = existsSync(FILE) ? readFileSync(FILE, 'utf8') : '';
  const body = sql.slice(sql.indexOf('CREATE OR REPLACE FUNCTION'));

  it('skips while a shop restore runs, before any write', () => {
    const guard = body.indexOf('IF public.is_restoring() THEN');
    expect(guard).toBeGreaterThan(-1);
    expect(guard).toBeLessThan(body.indexOf('UPDATE public.invoices'));
  });

  it('is an AFTER UPDATE trigger on sales, only for paid / status / void changes', () => {
    expect(body).toMatch(/AFTER UPDATE ON public\.sales/);
    expect(body).toMatch(/OLD\."paidAmount"\s+IS DISTINCT FROM NEW\."paidAmount"/);
    expect(body).toMatch(/OLD\."paymentStatus" IS DISTINCT FROM NEW\."paymentStatus"/);
    expect(body).toMatch(/\(OLD\.voided_at IS NULL\) <> \(NEW\.voided_at IS NULL\)/);
  });

  it('writes invoices only (books never read invoices)', () => {
    const fn = body.slice(0, body.indexOf('CREATE TRIGGER'));
    const writes = fn.match(/\b(UPDATE|INSERT INTO|DELETE FROM)\s+(public\.)?\w+/g) || [];
    expect(writes.length).toBeGreaterThan(0);
    for (const w of writes) expect(w).toMatch(/invoices$/);
  });

  it('a void cancels the automatic invoice, keeps it, never a GST invoice', () => {
    expect(body).toMatch(/SET status = 'CANCELLED'\s+WHERE tenant_id = NEW\.tenant_id\s+AND id = 'INV-' \|\| NEW\.id/);
    expect(body).not.toMatch(/deleted_at\s*=\s*(now|NOW)/);
  });

  it('carries a rollback note', () => {
    expect(sql).toMatch(/ROLLBACK:[\s\S]*DROP TRIGGER IF EXISTS trg_sales_invoice_follows_bill/);
  });
});
