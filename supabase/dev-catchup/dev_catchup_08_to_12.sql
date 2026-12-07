-- DEV ONLY (tiywdsbaymrnqmlkxupj), applied 6 Dec 2026, in this order.
--
-- dev_catchup_08_prod_function_bodies_c  ai_gst_input, complete_appointment, consume_fifo,
--                                        offset_supplier_credit_note, record_van_damage,
--                                        recost_purchase_batches, submit_van_eod,
--                                        sync_sales_return_items_from_blob, write_off_batch
-- dev_catchup_09_prod_function_bodies_d  ai_cash_bank, ai_cash_today, ai_expense_summary,
--                                        ai_gst_by_rate, ai_staff_pay, purchase_line_tax_verdict
-- dev_catchup_10_prod_function_bodies_e  bulk_add_products, convert_sale_to_invoice,
--                                        process_purchase_return, settle_supplier_payment,
--                                        transfer_inventory_atomic, write_sale_lines
--   Text of 08-10 = output of copy_prod_functions.gen.sql run READ-ONLY on production with
--   those names (CREATE OR REPLACE from pg_get_functiondef + exact REVOKE/GRANT). Not stored
--   here: production's bodies carry real shop names in comments. Exact text is in dev's
--   supabase_migrations.schema_migrations. Verified after: md5(prosrc), provolatile,
--   prosecdef, proconfig and proacl equal production for all 21.
--   Skipped (prod body calls something dev does not have in production's form):
--     gl_post_purchases            -> purchase_paid_at_counter(5 args, changed signature) and
--                                     gl_post_purchase_row (payable-gst branch)
--     post_client_payment_to_ledger -> ledger_account_provision(uuid,text,text), absent on dev
--
-- dev_catchup_11 / _12: grants rebuilt in production's ORDER. The grants were already the
-- same; schema_signature hashes proacl::text, which keeps entry order, and a REVOKE ... FROM
-- PUBLIC followed by GRANT ... TO PUBLIC puts the owner first.

-- ── dev_catchup_11_function_acl_order ──────────────────────────────────────
DO $$
DECLARE f regprocedure;
BEGIN
  FOREACH f IN ARRAY ARRAY[
    'public.complete_appointment(uuid,uuid,text,numeric,uuid,text)'::regprocedure,
    'public.convert_sale_to_invoice(text,uuid,text,text,text,text,text,text,integer,text,text)'::regprocedure,
    'public.sync_sales_return_items_from_blob()'::regprocedure]
  LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon, authenticated, service_role, postgres', f);
    EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO PUBLIC', f);
    EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO postgres', f);
    EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO anon', f);
    EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO authenticated', f);
    EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO service_role', f);
  END LOOP;
END $$;

-- ── dev_catchup_12_function_acl_order_b ────────────────────────────────────
DO $$
DECLARE
  f regprocedure;
  g text;
  rest text[];
BEGIN
  FOR f IN SELECT p.oid::regprocedure FROM pg_proc p
            WHERE p.pronamespace = 'public'::regnamespace
              AND p.proname IN ('auto_create_vehicle_inventory_location','current_tenant_id','get_cashier_names',
                  'is_admin_safe','is_global_admin','is_staff','is_tenant_admin','is_tenant_member','plan_modules',
                  'skip_stock_rows_for_services','soft_delete_row','tg_auto_enqueue_irn','tg_product_batches_classify',
                  'tg_sales_snapshot_customer_info')
              AND p.proacl[1]::text = 'postgres=X/postgres' AND p.proacl[2]::text = '=X/postgres'
  LOOP
    SELECT array_agg(pg_get_userbyid(a.grantee) ORDER BY a.ord) INTO rest
      FROM (SELECT x.grantee, row_number() OVER () AS ord
              FROM pg_proc p, LATERAL aclexplode(p.proacl) x
             WHERE p.oid = f) a
     WHERE a.grantee NOT IN (0, 'postgres'::regrole::oid);
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC, postgres', f);
    FOREACH g IN ARRAY rest LOOP
      EXECUTE format('REVOKE ALL ON FUNCTION %s FROM %I', f, g);
    END LOOP;
    EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO PUBLIC', f);
    EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO postgres', f);
    FOREACH g IN ARRAY rest LOOP
      EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO %I', f, g);
    END LOOP;
  END LOOP;
END $$;
