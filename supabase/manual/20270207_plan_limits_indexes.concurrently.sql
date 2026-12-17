-- Indexes for the plan-limit bill count (migration 20270207_plan_limits_server).
--
-- NOT A MIGRATION. Run by hand, OUTSIDE a transaction, one statement at a
-- time (CREATE INDEX CONCURRENTLY refuses to run inside one). CONCURRENTLY
-- does not block sales while it builds; a plain CREATE INDEX on sales would
-- (SHARE lock) on prod's small instance.
--
-- The first three are safe before or after the migration; the last three need
-- the migration first. All are safe to run again (IF NOT EXISTS).
-- The migration works without them; each bill's count is just slower.
--
-- If a build is interrupted it can leave an INVALID index behind. Check:
--   SELECT indexrelid::regclass FROM pg_index WHERE NOT indisvalid;
-- and if one of these is listed: DROP INDEX CONCURRENTLY <name>; then
-- run its CREATE again.

CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_sales_tenant_bill_date
  ON public.sales (tenant_id, date) WHERE deleted_at IS NULL;

CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_invoices_tenant_unpaired_date
  ON public.invoices (tenant_id, invoice_date) WHERE sale_id IS NULL AND deleted_at IS NULL;

CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_estimates_tenant_invoice_only_date
  ON public.estimates (tenant_id, estimate_date) WHERE doc_type = 'MANUAL_INVOICE' AND deleted_at IS NULL;

-- The few rows whose date is NULL or unreadable (placed by created_at). These
-- need public._bill_date_odd(text), so run them AFTER the migration.
CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_sales_tenant_odd_bill_date
  ON public.sales (tenant_id) WHERE deleted_at IS NULL AND public._bill_date_odd(date);

CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_invoices_tenant_unpaired_odd_date
  ON public.invoices (tenant_id) WHERE sale_id IS NULL AND deleted_at IS NULL AND public._bill_date_odd(invoice_date);

CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_estimates_tenant_invoice_only_odd_date
  ON public.estimates (tenant_id) WHERE doc_type = 'MANUAL_INVOICE' AND deleted_at IS NULL AND public._bill_date_odd(estimate_date);
