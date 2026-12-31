-- ==============================================================
-- Helper functions need a sign-in (20270204)
-- ==============================================================
-- One DO block ending in RAISE EXCEPTION ('ALL OK ...' or 'FAIL ...'), so
-- nothing persists. Builds a throwaway shop with fresh ids every run.
-- Run on DEV:  supabase db query --linked -f supabase/tests/helpers_need_sign_in_test.sql
-- With 20270204 undone, h1 fails (anon can execute them).
--
--   h1  the 16 helpers: anon cannot execute; authenticated and
--       service_role can
--   h2  the policy helpers left open on purpose still are
--       (current_tenant_id, is_global_admin, is_tenant_admin,
--       has_module_access, is_restoring)
--   h3  signed out: current_indian_fy refused; UPDATE of products touches
--       no row and raises nothing; INSERT refused by row security (not by a
--       missing function grant)
--   h4  signed in: current_indian_fy answers; the owner inserts and
--       updates a product; a STAFF login is refused by row security
--   h5  products tenant_insert / tenant_update: role authenticated,
--       expressions unchanged

CREATE OR REPLACE FUNCTION pg_temp.as_user(p_u text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('sub', p_u, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', p_u, true);
END $$;

CREATE OR REPLACE FUNCTION pg_temp.as_anon() RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('role', 'anon')::text, true);
  PERFORM set_config('request.jwt.claim.sub', '', true);
END $$;

DO $t$
DECLARE
  k  text := substr(md5(random()::text), 1, 8);
  t  uuid := gen_random_uuid();
  o  text := gen_random_uuid()::text;
  s  text := gen_random_uuid()::text;
  r  record;
  n  bigint;
  v  text;
  ok text[] := '{}';
  sigs text[] := ARRAY[
    'public.current_indian_fy(date)', 'public.can_write_inventory(text)',
    'public._billing_plan_key(text)', 'public._billing_refund_lease()',
    'public._ist_date(timestamp with time zone)', 'public.billing_grace_days()',
    'public.plan_rank(text)', 'public.plan_modules(text)',
    'public.gl_account_id(uuid,text)', 'public.gl_drop_source_journal(uuid,text,text)',
    'public.gl_is_credit_purchase(text)', 'public.gl_txn_date(text,date)',
    'public.sale_gst_amount(text,text,numeric)', 'public.sales_return_gst_amount(text,uuid,text,numeric)',
    'public.shop_backup_excluded()', 'public.products_tax_rate_follows()'];
  sig text;
BEGIN
  -- h1
  FOREACH sig IN ARRAY sigs LOOP
    IF to_regprocedure(sig) IS NULL THEN RAISE EXCEPTION 'FAIL h1: % missing', sig; END IF;
    IF has_function_privilege('anon', sig, 'EXECUTE') THEN
      RAISE EXCEPTION 'FAIL h1: anon can execute %', sig;
    END IF;
    IF NOT has_function_privilege('authenticated', sig, 'EXECUTE') OR NOT has_function_privilege('service_role', sig, 'EXECUTE') THEN
      RAISE EXCEPTION 'FAIL h1: authenticated / service_role cannot execute %', sig;
    END IF;
  END LOOP;
  ok := ok || format('h1 %s helpers: anon refused, signed-in kept', cardinality(sigs));

  -- h2
  FOREACH sig IN ARRAY ARRAY['public.current_tenant_id()', 'public.is_global_admin()', 'public.is_tenant_admin()',
                             'public.has_module_access(text)', 'public.is_restoring()'] LOOP
    IF NOT has_function_privilege('anon', sig, 'EXECUTE') THEN
      RAISE EXCEPTION 'FAIL h2: % no longer callable signed out (policies for role public call it)', sig;
    END IF;
  END LOOP;
  ok := ok || 'h2 policy helpers still open'::text;

  INSERT INTO public.tenants (id, name, slug) VALUES (t, 'helpers test ' || k, 'helpers-test-' || k);
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES
    (o, 'helpers owner', t, ARRAY['OWNER']), (s, 'helpers staff', t, ARRAY['STAFF']);
  INSERT INTO public.products (id, tenant_id, name) VALUES (k || 'P0', t, 'helpers product');

  -- h3
  PERFORM pg_temp.as_anon();
  EXECUTE 'SET LOCAL ROLE anon';
  BEGIN
    v := public.current_indian_fy(DATE '2026-03-31');
    EXECUTE 'RESET ROLE';
    RAISE EXCEPTION 'FAIL h3: anon ran current_indian_fy';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  UPDATE public.products SET name = name WHERE tenant_id = t;
  GET DIAGNOSTICS n = ROW_COUNT;
  IF n <> 0 THEN EXECUTE 'RESET ROLE'; RAISE EXCEPTION 'FAIL h3: anon updated % products', n; END IF;
  BEGIN
    INSERT INTO public.products (id, tenant_id, name) VALUES (k || 'PA', t, 'anon product');
    EXECUTE 'RESET ROLE';
    RAISE EXCEPTION 'FAIL h3: anon inserted a product';
  EXCEPTION WHEN insufficient_privilege THEN
    IF SQLERRM NOT LIKE '%row-level security%' THEN
      EXECUTE 'RESET ROLE';
      RAISE EXCEPTION 'FAIL h3: anon insert refused for the wrong reason: %', SQLERRM;
    END IF;
  END;
  EXECUTE 'RESET ROLE';
  ok := ok || 'h3 signed out: fy refused, product update no-op, insert refused by RLS'::text;

  -- h4
  PERFORM pg_temp.as_user(o);
  EXECUTE 'SET LOCAL ROLE authenticated';
  v := public.current_indian_fy(DATE '2026-03-31');
  IF v <> '2025-26' THEN EXECUTE 'RESET ROLE'; RAISE EXCEPTION 'FAIL h4: current_indian_fy gave %', v; END IF;
  INSERT INTO public.products (id, tenant_id, name) VALUES (k || 'P1', t, 'owner product');
  UPDATE public.products SET name = 'owner product 2' WHERE id = k || 'P1';
  GET DIAGNOSTICS n = ROW_COUNT;
  EXECUTE 'RESET ROLE';
  IF n <> 1 THEN RAISE EXCEPTION 'FAIL h4: owner updated % products, want 1', n; END IF;
  PERFORM pg_temp.as_user(s);
  EXECUTE 'SET LOCAL ROLE authenticated';
  BEGIN
    INSERT INTO public.products (id, tenant_id, name) VALUES (k || 'P2', t, 'staff product');
    EXECUTE 'RESET ROLE';
    RAISE EXCEPTION 'FAIL h4: STAFF inserted a product';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  EXECUTE 'RESET ROLE';
  ok := ok || 'h4 signed in: fy works, owner writes products, STAFF refused'::text;

  -- h5
  n := 0;
  FOR r IN SELECT policyname, roles::text AS roles, md5(coalesce(qual, '') || coalesce(with_check, '')) AS m
             FROM pg_policies WHERE schemaname = 'public' AND tablename = 'products'
              AND policyname IN ('tenant_insert', 'tenant_update') LOOP
    IF r.roles <> '{authenticated}' THEN RAISE EXCEPTION 'FAIL h5: % applies to %', r.policyname, r.roles; END IF;
    IF r.m NOT IN ('1a1869c425539993a149f12e9d9b9ba0', '5c7350388467bb1b3fcb63e244da143b') THEN
      RAISE EXCEPTION 'FAIL h5: % expression changed (%)', r.policyname, r.m;
    END IF;
    n := n + 1;
  END LOOP;
  IF n <> 2 THEN RAISE EXCEPTION 'FAIL h5: found % of the 2 products policies', n; END IF;
  ok := ok || 'h5 products policies on authenticated, expressions unchanged'::text;

  RAISE EXCEPTION 'ALL OK (rolled back, % checks): %', cardinality(ok), array_to_string(ok, ' || ');
END
$t$;
