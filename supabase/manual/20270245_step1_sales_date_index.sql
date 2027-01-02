-- STEP 1 of 20270245, run BEFORE supabase/migrations/20270245_cheaper_dashboard_reads.sql.
--
-- Alone, outside any transaction (no BEGIN, no other statement in the call):
-- CONCURRENTLY keeps bills saving while the index builds, and cannot run inside
-- a transaction, which is why it is not in the migration file.
--
-- Then check it. Both must be true:
--   SELECT indisvalid, indisready FROM pg_index
--    WHERE indexrelid = 'public.idx_sales_tenant_bill_date_c'::regclass;
--
-- If the build was cut off, a broken index of this name is left behind and
-- IF NOT EXISTS would accept it. Remove it (also alone), then run this again:
--   DROP INDEX CONCURRENTLY public.idx_sales_tenant_bill_date_c;
-- The migration refuses to run while the index is missing or broken.
CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_sales_tenant_bill_date_c
  ON public.sales (tenant_id, date COLLATE "C") WHERE deleted_at IS NULL;
