-- ==============================================================
-- Who may execute five SECURITY DEFINER functions (20270211)
-- ==============================================================
-- One DO block ending in RAISE EXCEPTION ('ALL OK ...' or 'FAIL ...'), so
-- nothing persists. A throwaway shop with fresh ids every run. Calls are made
-- as role authenticated / anon / service_role with JWT claims set, as
-- PostgREST does.
-- Run on DEV over MCP execute_sql, or: supabase db query --linked -f <this file>
-- Without 20270211, r1 fails.
--
--   r1  a staff login calling audit_outstanding_drift: permission denied (42501)
--   r2  the service role (the nightly-audit workflow) still runs it
--   r3  sync_client_outstanding_balance: anon and a staff login get
--       permission denied; the service role keeps EXECUTE
--   r4  the shop's own owner still calls create_order, settle_purchase_payment
--       and resolve_price for their own shop
--   r5  anon calling create_order, settle_purchase_payment, resolve_price:
--       permission denied (42501)
--   r6  catalog: no anon / PUBLIC EXECUTE left on the five; kept roles kept
-- A function missing from the database is skipped in r4 / r5.

CREATE OR REPLACE FUNCTION pg_temp.as_user(p_u text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('sub', p_u, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', p_u, true);
  PERFORM set_config('request.jwt.claim.role', 'authenticated', true);
END $$;
CREATE OR REPLACE FUNCTION pg_temp.as_anon() RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('role', 'anon')::text, true);
  PERFORM set_config('request.jwt.claim.sub', '', true);
  PERFORM set_config('request.jwt.claim.role', 'anon', true);
END $$;
CREATE OR REPLACE FUNCTION pg_temp.as_service() RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('role', 'service_role')::text, true);
  PERFORM set_config('request.jwt.claim.sub', '', true);
  PERFORM set_config('request.jwt.claim.role', 'service_role', true);
END $$;

DO $t$
DECLARE
  tag text := substr(md5(gen_random_uuid()::text), 1, 6);
  k text := 'RVK' || tag || '-';
  t uuid := gen_random_uuid(); o text := gen_random_uuid()::text; s text := gen_random_uuid()::text;
  w uuid := gen_random_uuid();
  d date := (now() AT TIME ZONE 'Asia/Kolkata')::date;
  st text; v numeric; n bigint; bad text; who text; fn text;
  ok text[] := '{}';
BEGIN
  INSERT INTO public.tenants (id, name, slug, plan, plan_paid_until)
  VALUES (t, 'Grant test ' || k, lower('grant-test-' || k), 'ENTERPRISE', now() + interval '30 days');
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (o, 'owner ' || k, t, ARRAY['OWNER']),
                                                              (s, 'staff ' || k, t, ARRAY['STAFF']);
  INSERT INTO public.business_profile (id, tenant_id, tax_mode) VALUES (k || 'BP', t, 'NONE');
  INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance, is_default)
  VALUES (k || 'CASH', t, 'Cash', 'CASH', 0, true);
  INSERT INTO public.inventory_locations (id, tenant_id, name, type) VALUES (w, t, 'W', 'WAREHOUSE');
  INSERT INTO public.products (id, tenant_id, name, "costPrice", "sellingPrice", "taxRate", tax_rate)
  VALUES (k || 'P1', t, 'item ' || k, 10, 30, 0, 0);
  INSERT INTO public.suppliers (id, tenant_id, name) VALUES (k || 'SUP', t, 'supplier ' || k);

  -- r1
  st := NULL;
  PERFORM pg_temp.as_user(s);
  EXECUTE 'SET LOCAL ROLE authenticated';
  BEGIN
    PERFORM * FROM public.audit_outstanding_drift(1000000000000);
  EXCEPTION WHEN OTHERS THEN st := SQLSTATE; END;
  EXECUTE 'RESET ROLE';
  IF st IS DISTINCT FROM '42501' THEN
    RAISE EXCEPTION 'FAIL r1: staff call to audit_outstanding_drift was not refused (sqlstate %)', COALESCE(st, 'none');
  END IF;
  ok := ok || 'r1 staff call to audit_outstanding_drift: permission denied'::text;

  -- r2 (threshold far above any drift, so it logs nothing; rolled back anyway)
  PERFORM pg_temp.as_service();
  EXECUTE 'SET LOCAL ROLE service_role';
  PERFORM * FROM public.audit_outstanding_drift(1000000000000);
  EXECUTE 'RESET ROLE';
  ok := ok || 'r2 service role still runs audit_outstanding_drift'::text;

  -- r3
  FOREACH who IN ARRAY ARRAY['anon', 'staff'] LOOP
    st := NULL;
    IF who = 'anon' THEN PERFORM pg_temp.as_anon(); EXECUTE 'SET LOCAL ROLE anon';
    ELSE PERFORM pg_temp.as_user(s); EXECUTE 'SET LOCAL ROLE authenticated'; END IF;
    BEGIN
      PERFORM public.sync_client_outstanding_balance(t);
    EXCEPTION WHEN OTHERS THEN st := SQLSTATE; END;
    EXECUTE 'RESET ROLE';
    IF st IS DISTINCT FROM '42501' THEN
      RAISE EXCEPTION 'FAIL r3: sync_client_outstanding_balance as % gave sqlstate % (want 42501)', who, COALESCE(st, 'none');
    END IF;
  END LOOP;
  IF NOT has_function_privilege('service_role', 'public.sync_client_outstanding_balance(uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION 'FAIL r3: service role lost sync_client_outstanding_balance';
  END IF;
  ok := ok || 'r3 sync_client_outstanding_balance: anon and staff permission denied, service role kept'::text;

  -- r4
  PERFORM pg_temp.as_user(o);
  EXECUTE 'SET LOCAL ROLE authenticated';
  IF to_regproc('public.create_order') IS NOT NULL THEN
    PERFORM public.create_order(p_tenant_id => t, p_client_id => NULL, p_client_name => 'x', p_order_type => 'B2B',
      p_price_tier => 'RETAIL', p_items => '[]'::jsonb, p_subtotal => 1, p_discount => 0, p_grand_total => 1,
      p_notes => k, p_requested_date => NULL, p_created_by => o);
  END IF;
  IF to_regproc('public.settle_purchase_payment') IS NOT NULL THEN
    PERFORM public.settle_purchase_payment(p_id => k || 'SP1', p_tenant_id => t, p_supplier_id => k || 'SUP',
      p_purchase_id => NULL, p_amount => 7, p_method => 'CASH', p_date => d, p_reference_no => NULL, p_note => NULL);
  END IF;
  IF to_regproc('public.resolve_price') IS NOT NULL THEN
    v := public.resolve_price(k || 'P1', 'RETAIL', 1, t);
  END IF;
  EXECUTE 'RESET ROLE';
  IF (to_regproc('public.create_order') IS NOT NULL AND (SELECT count(*) FROM public.orders WHERE tenant_id = t) <> 1)
     OR (to_regproc('public.settle_purchase_payment') IS NOT NULL
         AND NOT EXISTS (SELECT 1 FROM public.supplier_payments WHERE id = k || 'SP1' AND tenant_id = t))
     OR (to_regproc('public.resolve_price') IS NOT NULL AND v IS DISTINCT FROM 30::numeric) THEN
    RAISE EXCEPTION 'FAIL r4: own-shop calls did not work (orders %, payment %, price %)',
      (SELECT count(*) FROM public.orders WHERE tenant_id = t),
      EXISTS (SELECT 1 FROM public.supplier_payments WHERE id = k || 'SP1'), v;
  END IF;
  ok := ok || 'r4 owner still calls create_order, settle_purchase_payment, resolve_price for own shop'::text;

  -- r5
  FOREACH fn IN ARRAY ARRAY['create_order', 'settle_purchase_payment', 'resolve_price'] LOOP
    CONTINUE WHEN to_regproc('public.' || fn) IS NULL;
    st := NULL;
    PERFORM pg_temp.as_anon();
    EXECUTE 'SET LOCAL ROLE anon';
    BEGIN
      IF fn = 'create_order' THEN
        PERFORM public.create_order(p_tenant_id => t, p_client_id => NULL, p_client_name => 'x', p_order_type => 'B2B',
          p_price_tier => 'RETAIL', p_items => '[]'::jsonb, p_subtotal => 1, p_discount => 0, p_grand_total => 1,
          p_notes => k, p_requested_date => NULL, p_created_by => NULL);
      ELSIF fn = 'settle_purchase_payment' THEN
        PERFORM public.settle_purchase_payment(p_id => k || 'SPX', p_tenant_id => t, p_supplier_id => k || 'SUP',
          p_purchase_id => NULL, p_amount => 7, p_method => 'CASH', p_date => d, p_reference_no => NULL, p_note => NULL);
      ELSE
        v := public.resolve_price(k || 'P1', 'RETAIL', 1, t);
      END IF;
    EXCEPTION WHEN OTHERS THEN st := SQLSTATE; END;
    EXECUTE 'RESET ROLE';
    IF st IS DISTINCT FROM '42501' THEN
      RAISE EXCEPTION 'FAIL r5: anon call to % gave sqlstate % (want 42501)', fn, COALESCE(st, 'none');
    END IF;
  END LOOP;
  ok := ok || 'r5 anon: create_order, settle_purchase_payment, resolve_price permission denied'::text;

  -- r6
  SELECT string_agg(p.oid::regprocedure::text, ', ') INTO bad FROM pg_proc p
   WHERE p.pronamespace = 'public'::regnamespace
     AND p.proname IN ('audit_outstanding_drift', 'sync_client_outstanding_balance',
                       'create_order', 'settle_purchase_payment', 'resolve_price')
     AND (has_function_privilege('anon', p.oid, 'EXECUTE')
          OR p.proacl IS NULL OR p.proacl::text ~ '(^\{|,)=X/'
          OR NOT has_function_privilege('service_role', p.oid, 'EXECUTE')
          OR (p.proname IN ('audit_outstanding_drift', 'sync_client_outstanding_balance')
              AND has_function_privilege('authenticated', p.oid, 'EXECUTE'))
          OR (p.proname IN ('create_order', 'settle_purchase_payment', 'resolve_price')
              AND NOT has_function_privilege('authenticated', p.oid, 'EXECUTE')));
  IF bad IS NOT NULL THEN RAISE EXCEPTION 'FAIL r6: grants not as expected on %', bad; END IF;
  ok := ok || 'r6 catalog: no anon / PUBLIC execute on the five; service role and signed-in kept where meant'::text;

  RAISE EXCEPTION 'ALL OK (rolled back, % checks): %', cardinality(ok), array_to_string(ok, ' || ');
END
$t$;
