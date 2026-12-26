-- Undo of 20270245_cheaper_dashboard_reads: the previous bodies, exactly.
-- Expected md5(prosrc) after: get_dashboard_kpis 721ae9269d07563e56e76064f66ff6b4,
-- _restore_needs_tables 1aae80b7a89dd5a1aa952309c7ad4f57.
SET LOCAL lock_timeout = '10s';
DROP INDEX IF EXISTS public.idx_sales_tenant_bill_date_c;
DROP FUNCTION IF EXISTS public.schema_signature_all();

DO $undo$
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
  IF position(v_old IN v_def) > 0 THEN RETURN; END IF;
  IF position(v_new IN v_def) = 0 THEN RAISE EXCEPTION 'undo 20270245: get_dashboard_kpis changed since'; END IF;
  EXECUTE replace(v_def, v_new, v_old);
END
$undo$;

CREATE OR REPLACE FUNCTION public._restore_needs_tables()
RETURNS text[]
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path TO 'public'
AS $$
  SELECT COALESCE(array_agg(table_name ORDER BY table_name), ARRAY[]::text[])
    FROM public.shop_backup_tables() WHERE mode = 'RESTORE'
$$;
REVOKE ALL ON FUNCTION public._restore_needs_tables() FROM PUBLIC, anon, authenticated;
