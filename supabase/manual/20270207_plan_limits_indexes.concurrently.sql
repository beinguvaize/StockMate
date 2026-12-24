-- Indexes for the plan-limit bill count (migration 20270207_plan_limits_server).
--
-- NOT A MIGRATION. Run by hand, OUTSIDE a transaction, one statement at a
-- time (CREATE INDEX CONCURRENTLY refuses to run inside one). CONCURRENTLY
-- does not block sales while it builds; a plain CREATE INDEX on sales would
-- (SHARE lock) on prod's small instance.
--
-- ORDER ON PROD: build the first three (range) BEFORE applying the migration,
-- so the guards are fast from the first bill; build the last three (odd
-- dates) AFTER it, since they are built on public._bill_date_odd(). All are
-- safe to run again (IF NOT EXISTS).
--
-- BEFORE the last three: signed-in logins must be able to run the function, or
-- every direct write of a bill by the phone or the web is refused (42501).
-- This must answer true:
--   SELECT has_function_privilege('authenticated', 'public._bill_date_odd(text)', 'EXECUTE');
--
-- REBUILD: the last three store _bill_date_odd()'s answers. Whenever that
-- function changes (as it did on 17 Dec 2026 for absurd years), drop them
-- (DROP INDEX CONCURRENTLY) and build them again, or they answer the old rule.
-- The migration works without them; each bill's count is just slower.
--
-- If a build is interrupted it can leave an INVALID index behind. Check:
--   SELECT indexrelid::regclass FROM pg_index WHERE NOT indisvalid;
-- An index left INVALID is never used, but IF NOT EXISTS skips it, so a plain
-- re-run does NOT fix it: DROP INDEX CONCURRENTLY <name>; then run its
-- CREATE again.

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
