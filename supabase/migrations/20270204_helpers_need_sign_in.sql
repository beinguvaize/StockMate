-- ============================================================================
-- Helper functions need a sign-in (no more PUBLIC / anon EXECUTE)
-- ============================================================================
--
-- Grants and two policy role lists only. No body, signature, owner,
-- SECURITY, volatility or settings change, so no md5(prosrc) changes.
--
-- On production (15 Dec 2026) these public functions were executable by
-- PUBLIC and anon. Every caller was checked (function bodies, row policies
-- in every schema, views, column defaults, check constraints, index
-- expressions, triggers, web src/, phone mobile_app/, desktop-rs/,
-- landing-src/, edge functions):
--
--   current_indian_fy(date)        called only by SECURITY DEFINER functions
--                                  (process_sale, convert_sale_to_invoice,
--                                  issue_invoice_number, next_invoice_number)
--   can_write_inventory(text)      products policies tenant_insert /
--                                  tenant_update (see below); web reads the
--                                  rule from rbac.js, never calls it
--   _billing_plan_key(text), _ist_date(timestamptz), billing_grace_days(),
--   plan_rank(text)                billing / plan functions, all DEFINER
--   _billing_refund_lease()        DEFINER billing functions, an invoker
--                                  function and the view
--                                  billing_refunds_attention, all of them
--                                  service-role only
--   plan_modules(text)             has_module_access (DEFINER) and the ai-ask
--                                  edge function, which calls it with the
--                                  user's own sign-in (authenticated)
--   gl_account_id(uuid,text), gl_drop_source_journal(uuid,text,text),
--   gl_is_credit_purchase(text)    GL posting functions, all DEFINER
--   gl_txn_date(text,date)         GL posting (DEFINER) and get_unpaid_sales
--                                  (invoker, granted to authenticated only)
--   sale_gst_amount(text,text,numeric),
--   sales_return_gst_amount(text,uuid,text,numeric)
--                                  DEFINER reports / GL, and the invoker AI
--                                  functions granted to authenticated only
--   shop_backup_excluded()         shop_backup_tables (DEFINER)
--   products_tax_rate_follows()    a trigger function (trigger firing does
--                                  not check EXECUTE; nobody calls it)
-- No web, phone or landing code calls any of them before sign-in (login,
-- sign-up, password reset, pricing page): none calls them at all.
-- They lose PUBLIC and anon; authenticated and service_role keep EXECUTE.
--
-- can_write_inventory and the products policies. tenant_insert and
-- tenant_update on public.products are written for role "public", so they
-- are evaluated for anon too, and a policy runs with the querying role's
-- rights: without EXECUTE an anon UPDATE of products would fail with
-- "permission denied for function can_write_inventory" instead of touching
-- no row. Both policies now apply to authenticated only, expressions
-- unchanged. For anon nothing changes in effect: no INSERT or UPDATE policy
-- applies, so an INSERT is refused by RLS (as before: can_write_inventory
-- was false signed out) and an UPDATE touches no row (as before).
--
-- Left callable signed out ON PURPOSE (as 20270140 decided):
--   current_tenant_id(), is_global_admin(), is_tenant_admin(),
--   has_module_access(text) -- row policies for role public on many tables
--   (and storage.objects) call them; signed out they return NULL / false.
--   is_restoring() -- invoker trigger functions call it on writes; it only
--   reads a setting.
--
-- Undo: supabase/tests/helpers_need_sign_in_undo.sql
-- ============================================================================

DO $grants$
DECLARE
  r record;
  v_oid oid;
BEGIN
  FOR r IN SELECT * FROM (VALUES
    ('public.current_indian_fy(date)'),
    ('public.can_write_inventory(text)'),
    ('public._billing_plan_key(text)'),
    ('public._billing_refund_lease()'),
    ('public._ist_date(timestamp with time zone)'),
    ('public.billing_grace_days()'),
    ('public.plan_rank(text)'),
    ('public.plan_modules(text)'),
    ('public.gl_account_id(uuid,text)'),
    ('public.gl_drop_source_journal(uuid,text,text)'),
    ('public.gl_is_credit_purchase(text)'),
    ('public.gl_txn_date(text,date)'),
    ('public.sale_gst_amount(text,text,numeric)'),
    ('public.sales_return_gst_amount(text,uuid,text,numeric)'),
    ('public.shop_backup_excluded()'),
    ('public.products_tax_rate_follows()')
  ) AS x(sig) LOOP
    v_oid := to_regprocedure(r.sig);
    IF v_oid IS NULL THEN
      RAISE EXCEPTION '% does not exist; nothing changed', r.sig;
    END IF;
    EXECUTE format('REVOKE EXECUTE ON FUNCTION %s FROM PUBLIC, anon', v_oid::regprocedure);
    EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO authenticated, service_role', v_oid::regprocedure);
  END LOOP;
END $grants$;

DO $policies$
DECLARE
  r record;
  v_roles text;
  v_md5 text;
BEGIN
  FOR r IN SELECT * FROM (VALUES
    ('tenant_insert', 'INSERT', '1a1869c425539993a149f12e9d9b9ba0'),
    ('tenant_update', 'UPDATE', '5c7350388467bb1b3fcb63e244da143b')
  ) AS x(pol, cmd, md5) LOOP
    SELECT roles::text, md5(coalesce(qual, '') || coalesce(with_check, ''))
      INTO v_roles, v_md5
      FROM pg_policies WHERE schemaname = 'public' AND tablename = 'products' AND policyname = r.pol AND cmd = r.cmd;
    IF v_md5 IS NULL THEN
      RAISE EXCEPTION 'products.% (%) not found; nothing changed', r.pol, r.cmd;
    END IF;
    IF v_md5 <> r.md5 THEN
      RAISE EXCEPTION 'products.% differs from production''s on 15 Dec 2026 (md5 %); nothing changed', r.pol, v_md5;
    END IF;
    IF v_roles NOT IN ('{public}', '{authenticated}') THEN
      RAISE EXCEPTION 'products.% applies to %, expected {public}; nothing changed', r.pol, v_roles;
    END IF;
    EXECUTE format('ALTER POLICY %I ON public.products TO authenticated', r.pol);
  END LOOP;
END $policies$;

DO $check$
DECLARE
  r record;
BEGIN
  FOR r IN SELECT p.oid::regprocedure AS sig FROM pg_proc p
            WHERE p.oid IN (
              to_regprocedure('public.current_indian_fy(date)'), to_regprocedure('public.can_write_inventory(text)'),
              to_regprocedure('public._billing_plan_key(text)'), to_regprocedure('public._billing_refund_lease()'),
              to_regprocedure('public._ist_date(timestamp with time zone)'), to_regprocedure('public.billing_grace_days()'),
              to_regprocedure('public.plan_rank(text)'), to_regprocedure('public.plan_modules(text)'),
              to_regprocedure('public.gl_account_id(uuid,text)'), to_regprocedure('public.gl_drop_source_journal(uuid,text,text)'),
              to_regprocedure('public.gl_is_credit_purchase(text)'), to_regprocedure('public.gl_txn_date(text,date)'),
              to_regprocedure('public.sale_gst_amount(text,text,numeric)'),
              to_regprocedure('public.sales_return_gst_amount(text,uuid,text,numeric)'),
              to_regprocedure('public.shop_backup_excluded()'), to_regprocedure('public.products_tax_rate_follows()'))
  LOOP
    IF has_function_privilege('anon', r.sig, 'EXECUTE') THEN
      RAISE EXCEPTION '%: anon can still execute', r.sig;
    END IF;
    IF NOT has_function_privilege('authenticated', r.sig, 'EXECUTE')
       OR NOT has_function_privilege('service_role', r.sig, 'EXECUTE') THEN
      RAISE EXCEPTION '%: authenticated or service_role lost EXECUTE', r.sig;
    END IF;
  END LOOP;
  IF (SELECT count(*) FROM pg_policies WHERE schemaname = 'public' AND tablename = 'products'
        AND policyname IN ('tenant_insert', 'tenant_update') AND roles = '{authenticated}'::name[]) <> 2 THEN
    RAISE EXCEPTION 'products policies: not both on authenticated';
  END IF;
END $check$;

NOTIFY pgrst, 'reload schema';
