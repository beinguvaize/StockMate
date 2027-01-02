-- 20270245: three reads that cost far more than their answer is worth.
-- No figure, rule or permission changes; every function answers what it did.
--
--   get_dashboard_kpis     looked up each product's stock balance twice, one
--                          product at a time. Now one pass over the shop's
--                          balances. It also read every bill of the shop to
--                          find today's: its date bounds compare in the "C"
--                          collation, which no index offered. Now one does.
--   _restore_needs_tables  (backup_status, asked on every Dashboard open by an
--                          owner) worked out the whole restore ORDER from the
--                          foreign keys, then threw the order away and kept the
--                          names. Now it reads the names. The restore itself
--                          still uses shop_backup_tables() for its order.
--   schema_signature_all   new: the CI schema check's list as ONE answer. The
--                          check pages through schema_signature() 1,000 rows
--                          at a time and every page works out the whole list
--                          again (5 times for about 4,400 rows).
--                          scripts/check-schema-drift.sh uses it when present.
--
-- FIRST run supabase/manual/20270245_step1_sales_date_index.sql, on its own: it
-- builds the index without holding up bills. This file checks it is there and whole.
--
-- Undo: supabase/tests/cheaper_dashboard_reads_undo.sql
-- Test: supabase/tests/cheaper_dashboard_reads_test.sql

SET LOCAL lock_timeout = '10s';

DO $idx$
DECLARE
  v_oid oid := to_regclass('public.idx_sales_tenant_bill_date_c');
BEGIN
  IF v_oid IS NULL THEN
    -- A database being built from these files has no bills to hold up.
    IF EXISTS (SELECT 1 FROM public.sales) THEN
      RAISE EXCEPTION '20270245: idx_sales_tenant_bill_date_c is missing. Run supabase/manual/20270245_step1_sales_date_index.sql first; nothing changed';
    END IF;
    CREATE INDEX idx_sales_tenant_bill_date_c
      ON public.sales (tenant_id, date COLLATE "C") WHERE deleted_at IS NULL;
    RETURN;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_index i WHERE i.indexrelid = v_oid AND i.indisvalid AND i.indisready) THEN
    RAISE EXCEPTION '20270245: idx_sales_tenant_bill_date_c is broken (its build was cut off). Drop it and run step 1 again; nothing changed';
  END IF;
  IF pg_get_indexdef(v_oid) <> 'CREATE INDEX idx_sales_tenant_bill_date_c ON public.sales USING btree (tenant_id, date COLLATE "C") WHERE (deleted_at IS NULL)' THEN
    RAISE EXCEPTION '20270245: idx_sales_tenant_bill_date_c is a different index: %; nothing changed', pg_get_indexdef(v_oid);
  END IF;
END
$idx$;

-- Edited in place, so the shop check added since 20261230 is kept as it is.
DO $mig$
DECLARE
  v_def text := pg_get_functiondef('public.get_dashboard_kpis(uuid, text)'::regprocedure);
  v_old text := $old$             (SELECT sum(COALESCE(b.quantity, 0)) FROM public.inventory_balances b
               WHERE b.tenant_id = p_tenant_id AND b.product_id = pr.id) AS bal_qty,
             (SELECT count(*) FROM public.inventory_balances b
               WHERE b.tenant_id = p_tenant_id AND b.product_id = pr.id) AS bal_rows
        FROM public.products pr
$old$;
  v_new text := $new$             bq.bal_qty,
             COALESCE(bq.bal_rows, 0) AS bal_rows
        FROM public.products pr
        -- one pass over the shop's balances (20270245)
        LEFT JOIN (SELECT b.product_id, sum(COALESCE(b.quantity, 0)) AS bal_qty, count(*) AS bal_rows
                     FROM public.inventory_balances b
                    WHERE b.tenant_id = p_tenant_id
                    GROUP BY b.product_id) bq ON bq.product_id = pr.id
$new$;
BEGIN
  IF position(v_new IN v_def) > 0 THEN RETURN; END IF;   -- already applied
  IF (length(v_def) - length(replace(v_def, v_old, ''))) <> length(v_old) THEN
    RAISE EXCEPTION '20270245: get_dashboard_kpis is not the body this migration was written for; nothing changed';
  END IF;
  EXECUTE replace(v_def, v_old, v_new);
END
$mig$;

-- The same names as shop_backup_tables() mode RESTORE, without the order.
-- The test compares the two; change them together.
CREATE OR REPLACE FUNCTION public._restore_needs_tables()
RETURNS text[]
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path TO 'public'
AS $$
  SELECT COALESCE(array_agg(c.relname::text ORDER BY c.relname::text), ARRAY[]::text[])
    FROM pg_catalog.pg_class c
    JOIN pg_catalog.pg_attribute a ON a.attrelid = c.oid
     AND a.attname = 'tenant_id' AND a.attnum > 0 AND NOT a.attisdropped
   WHERE c.relnamespace = 'public'::regnamespace AND c.relkind IN ('r', 'p')
     AND left(c.relname::text, 1) <> '_'
     AND c.relname <> 'e_invoice_irn'   -- PRESERVE, not RESTORE
     AND NOT (c.relname::text = ANY (public.shop_backup_excluded()))
$$;
REVOKE ALL ON FUNCTION public._restore_needs_tables() FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.schema_signature_all()
RETURNS jsonb
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path TO 'public', 'pg_catalog'
AS $$
  SELECT jsonb_agg(jsonb_build_object('entry', s.entry)) FROM public.schema_signature() s
$$;
REVOKE ALL ON FUNCTION public.schema_signature_all() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.schema_signature_all() TO service_role;
