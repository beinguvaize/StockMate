-- Second access fix, part 1 of 2: grants and delete policies only.
-- (Follows 20270131_close_access_holes, on production. Part 2,
-- 20270141_close_access_holes_2_shop_check, changes function bodies and is
-- written to run after 20270132-20270136.)
--
-- No function body changes here, so no md5(pg_get_functiondef) changes:
-- pg_get_functiondef prints no grants, and REVOKE/GRANT/ALTER POLICY touch
-- only proacl / pg_policy. That is why this file can run today, before or
-- after 20270132-20270136, in any order.
--
-- Not touched here, because 20270132-20270136 create, replace or drop them
-- and restate their own grants: settle_client_payment (8 -> 9 arguments),
-- settle_sale_payment, _client_balance, _fifo_replay_client_payments,
-- _trg_payments_recalc_outstanding, _trg_sales_recalc_outstanding,
-- gl_post_client_payments, post_sale_to_ledger, audit_sale_ledger,
-- caller_may, delete_sale, delete_purchase, _trg_client_delete_needs_settled.
--
-- A. Functions that signed-out callers (anon / PUBLIC) could run.
--    * No client at all needs these, so only the service role keeps them:
--        gl_post_sale_row, gl_post_client_payment_row, gl_post_purchase_row,
--        gl_post_sale_receipt_row, gl_post_supplier_payment_row
--          (each takes a whole row and posts it to the accounts of the shop
--           named in it; only their SECURITY DEFINER trigger wrappers
--           gl_post_sales / _client_payments / _purchases / _sale_receipts /
--           _supplier_payments call them, and those run as the owner);
--        run_sale_items_reconciliation (pg_cron, runs as postgres);
--        rls_auto_enable (an event trigger; nobody calls it);
--        every trigger function (33 were granted to anon), except the five
--          the rework branches replace.
--    * Signed-in apps call these, signed-out callers never do; anon/PUBLIC
--      lose them, authenticated and service_role keep them:
--        complete_appointment, convert_sale_to_invoice, log_audit_event,
--        get_cashier_names, get_my_tenant_context, get_my_effective_plan,
--        get_my_tenant_plan, is_admin, is_admin_check, is_admin_safe,
--        is_staff, is_tenant_member.
--    * Left callable signed out ON PURPOSE: current_tenant_id,
--      is_global_admin, is_tenant_admin, can_write_inventory,
--      has_module_access. Row policies (on public tables and on
--      storage.objects) call them, and a policy is evaluated with the
--      querying role's rights: revoking them from anon would turn every
--      signed-out read of those tables into an error. Signed out they return
--      NULL / false and read nothing but the caller's own row.
--
-- C. Hard DELETE on five tables needed only shop membership. No app
--    hard-deletes from them (suppliers are soft-deleted with an UPDATE;
--    return lines, serial lines and route stops are removed by SECURITY
--    DEFINER functions or FK cascades, which RLS does not apply to). They now
--    follow client_payments: the shop's owner, or a global admin.
--      orders, route_stops, sale_item_serials, sales_return_items, suppliers
--    Left for the owner to decide: estimates (the desktop's offline queue
--    hard-deletes them; also an ALL policy), price_lists (the web deletes
--    price tiers for any member), serial_numbers (an ALL policy).
--
-- Grants, policies only: signatures, SECURITY, owner, settings and bodies
-- are unchanged. No new triggers.
--
-- v_strict: on production every function and policy named here must exist
-- and match. (The local rules harness runs a copy with this set to false.)
DO $all$
DECLARE
  v_strict boolean := true;
  r record;
  v_oid oid;
BEGIN
  -- ── A. grants ─────────────────────────────────────────────────────────────
  FOR r IN SELECT * FROM (VALUES
    ('gl_post_sale_row(sales)', false),
    ('gl_post_client_payment_row(client_payments)', false),
    ('gl_post_purchase_row(purchases)', false),
    ('gl_post_sale_receipt_row(account_transactions)', false),
    ('gl_post_supplier_payment_row(supplier_payments)', false),
    ('run_sale_items_reconciliation()', false),
    ('rls_auto_enable()', false),
    ('complete_appointment(uuid,uuid,text,numeric,uuid,text)', true),
    ('convert_sale_to_invoice(text,uuid,text,text,text,text,text,text,integer,text,text)', true),
    ('log_audit_event(text,text,text,text,jsonb)', true),
    ('get_cashier_names(text[])', true),
    ('get_my_tenant_context()', true),
    ('get_my_effective_plan()', true),
    ('get_my_tenant_plan()', true),
    ('is_admin()', true),
    ('is_admin_check()', true),
    ('is_admin_safe()', true),
    ('is_staff()', true),
    ('is_tenant_member()', true)
  ) AS t(sig, signed_in) LOOP
    v_oid := to_regprocedure('public.' || r.sig);
    IF v_oid IS NULL THEN
      IF v_strict THEN RAISE EXCEPTION '% is missing', r.sig; END IF;
      RAISE NOTICE 'skipped (missing here): %', r.sig;
      CONTINUE;
    END IF;
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon', v_oid::regprocedure);
    IF r.signed_in THEN
      EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO authenticated, service_role', v_oid::regprocedure);
    ELSE
      EXECUTE format('REVOKE ALL ON FUNCTION %s FROM authenticated', v_oid::regprocedure);
      EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO service_role', v_oid::regprocedure);
    END IF;
  END LOOP;

  -- ── A. trigger functions: no client calls a trigger function ─────────────
  -- (Postgres checks EXECUTE on a trigger function only when the trigger is
  -- created, never when it fires, so this changes nothing for any write.)
  -- Skipped: the trigger functions the open rework branches replace.
  FOR r IN SELECT p.oid FROM pg_proc p
            WHERE p.pronamespace = 'public'::regnamespace
              AND p.prorettype = 'trigger'::regtype
              AND p.proname NOT IN ('_trg_payments_recalc_outstanding', '_trg_sales_recalc_outstanding',
                                    'gl_post_client_payments', 'post_sale_to_ledger',
                                    '_trg_client_delete_needs_settled')
              AND (has_function_privilege('anon', p.oid, 'EXECUTE')
                   OR has_function_privilege('authenticated', p.oid, 'EXECUTE')) LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon, authenticated', r.oid::regprocedure);
    EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO service_role', r.oid::regprocedure);
  END LOOP;

  -- ── C. hard delete is the owner's ─────────────────────────────────────────
  FOR r IN SELECT * FROM (VALUES
    ('orders', 'orders_del'),
    ('route_stops', 'tenant_delete'),
    ('sale_item_serials', 'sale_item_serials_tenant_delete'),
    ('sales_return_items', 'sales_return_items_tenant_delete'),
    ('suppliers', 'tenant_delete')
  ) AS t(tbl, pol) LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_policies WHERE schemaname = 'public' AND tablename = r.tbl
                    AND policyname = r.pol AND cmd = 'DELETE'
                    AND qual = '((tenant_id = ( SELECT current_tenant_id() AS current_tenant_id)) OR ( SELECT is_global_admin() AS is_global_admin))') THEN
      IF v_strict THEN RAISE EXCEPTION '%.% is missing or changed since 6 Dec 2026', r.tbl, r.pol; END IF;
      RAISE NOTICE 'skipped (not the production policy here): %.%', r.tbl, r.pol;
      CONTINUE;
    END IF;
    EXECUTE format('ALTER POLICY %I ON public.%I USING (((tenant_id = (SELECT public.current_tenant_id())) '
                   'AND (SELECT public.is_tenant_admin())) OR (SELECT public.is_global_admin()))', r.pol, r.tbl);
  END LOOP;
END
$all$;

-- ── what was meant is what landed ───────────────────────────────────────────
DO $post$
DECLARE r record; v_bad text;
BEGIN
  -- no SECURITY DEFINER function a signed-out caller can run, except the
  -- policy helpers kept on purpose (and whatever the rework branches own)
  SELECT string_agg(p.oid::regprocedure::text, ', ') INTO v_bad
    FROM pg_proc p
   WHERE p.pronamespace = 'public'::regnamespace AND p.prosecdef
     AND p.prorettype <> 'trigger'::regtype
     AND has_function_privilege('anon', p.oid, 'EXECUTE')
     AND p.proname NOT IN ('current_tenant_id', 'is_global_admin', 'is_tenant_admin',
                           'can_write_inventory', 'has_module_access',
                           -- owned by the open rework branches (reported, not changed here)
                           'settle_client_payment', 'settle_sale_payment', 'delete_sale', 'adjust_inventory_atomic',
                           '_client_balance', '_fifo_replay_client_payments', 'audit_sale_ledger',
                           'caller_may', 'delete_purchase', '_trg_client_delete_needs_settled')
     -- only on a full (production-shaped) schema; the local harness grants every function to anon
     AND to_regprocedure('public.get_dashboard_kpis(uuid,text)') IS NOT NULL;
  IF v_bad IS NOT NULL THEN RAISE EXCEPTION 'still callable signed out: %', v_bad; END IF;

  FOR r IN SELECT p.oid FROM pg_proc p WHERE p.pronamespace = 'public'::regnamespace
              AND p.proname IN ('gl_post_sale_row', 'gl_post_client_payment_row', 'gl_post_purchase_row',
                                'gl_post_sale_receipt_row', 'gl_post_supplier_payment_row',
                                'run_sale_items_reconciliation', 'rls_auto_enable') LOOP
    IF has_function_privilege('authenticated', r.oid, 'EXECUTE') OR has_function_privilege('anon', r.oid, 'EXECUTE') THEN
      RAISE EXCEPTION '% is still callable by a client', r.oid::regprocedure;
    END IF;
  END LOOP;

  SELECT string_agg(p.proname, ', ') INTO v_bad FROM pg_proc p
   WHERE p.pronamespace = 'public'::regnamespace AND p.prorettype = 'trigger'::regtype
     AND p.proname NOT IN ('_trg_payments_recalc_outstanding', '_trg_sales_recalc_outstanding',
                           'gl_post_client_payments', 'post_sale_to_ledger', '_trg_client_delete_needs_settled')
     AND (has_function_privilege('anon', p.oid, 'EXECUTE') OR has_function_privilege('authenticated', p.oid, 'EXECUTE'));
  IF v_bad IS NOT NULL THEN RAISE EXCEPTION 'trigger functions still granted to clients: %', v_bad; END IF;

  -- the signed-in apps keep what they call
  FOR r IN SELECT p.oid FROM pg_proc p WHERE p.pronamespace = 'public'::regnamespace
              AND p.proname IN ('complete_appointment', 'convert_sale_to_invoice', 'log_audit_event',
                                'get_cashier_names', 'get_my_tenant_context', 'get_my_effective_plan',
                                'process_sale', 'process_purchase', 'edit_sale', 'get_dashboard_kpis',
                                'current_tenant_id', 'is_global_admin', 'is_tenant_admin') LOOP
    IF NOT has_function_privilege('authenticated', r.oid, 'EXECUTE') THEN
      RAISE EXCEPTION '% lost EXECUTE for signed-in apps', r.oid::regprocedure;
    END IF;
  END LOOP;

  -- the five delete policies need the owner
  IF EXISTS (SELECT 1 FROM pg_policies WHERE schemaname = 'public' AND cmd = 'DELETE'
              AND tablename IN ('orders', 'route_stops', 'sale_item_serials', 'sales_return_items', 'suppliers')
              AND permissive = 'PERMISSIVE' AND qual NOT LIKE '%is_tenant_admin()%') THEN
    RAISE EXCEPTION 'a delete policy on the five tables still lacks the owner check';
  END IF;
END
$post$;
