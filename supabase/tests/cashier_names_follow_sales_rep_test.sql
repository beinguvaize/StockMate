-- ==============================================================
-- get_cashier_names names the sales rep of a bill in the caller's shop
-- (20270206)
-- ==============================================================
-- One DO block ending in RAISE EXCEPTION ('ALL OK ...' or 'FAIL ...'), so
-- nothing persists. Builds two throwaway shops with fresh ids every run
-- (DELETE is a soft delete on DEV, so a reused id would silently no-op).
-- Run on DEV:  supabase db query --linked -f supabase/tests/cashier_names_follow_sales_rep_test.sql
-- With 20270206 undone, c1 fails (the rep XB gets no row).
--
-- Shop A: owner OA, staff SA. Shop B: owner OB, staff XB, YB, ZB.
-- Bills in A: one with no bookedBy and salesRepId = XB, one bookedBy = YB.
--   c1  OA asks [SA, XB, YB, ZB, OB]: SA (staff), XB (rep of an A bill),
--       YB (booked an A bill); not ZB or OB (no bill in A)
--   c2  OB asks [SA, OA]: nothing (A's people made no bill in B);
--       OB asks [XB]: own staff
--   c3  a sign-in with no users row gets nothing
--   c4  one signature; STABLE, SECURITY DEFINER, search_path=public;
--       anon cannot execute, authenticated can

CREATE OR REPLACE FUNCTION pg_temp.as_user(p_u text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('sub', p_u, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', p_u, true);
END $$;

DO $t$
DECLARE
  k  text := substr(md5(random()::text), 1, 8);
  ta uuid := gen_random_uuid(); tb uuid := gen_random_uuid();
  oa text := gen_random_uuid()::text; sa text := gen_random_uuid()::text;
  ob text := gen_random_uuid()::text; xb text := gen_random_uuid()::text;
  yb text := gen_random_uuid()::text; zb text := gen_random_uuid()::text;
  got text;
  ok text[] := '{}';
BEGIN
  INSERT INTO public.tenants (id, name, slug) VALUES
    (ta, 'cashier test A ' || k, 'cashier-test-a-' || k), (tb, 'cashier test B ' || k, 'cashier-test-b-' || k);
  INSERT INTO public.users (id, name, email, tenant_id, roles) VALUES
    (oa, 'OA', 'oa-' || k || '@example.test', ta, ARRAY['OWNER']),
    (sa, 'SA', 'sa-' || k || '@example.test', ta, ARRAY['STAFF']),
    (ob, 'OB', 'ob-' || k || '@example.test', tb, ARRAY['OWNER']),
    (xb, 'XB', 'xb-' || k || '@example.test', tb, ARRAY['STAFF']),
    (yb, 'YB', 'yb-' || k || '@example.test', tb, ARRAY['STAFF']),
    (zb, 'ZB', 'zb-' || k || '@example.test', tb, ARRAY['STAFF']);
  INSERT INTO public.sales (id, tenant_id, "bookedBy", "salesRepId") VALUES
    ('cn-' || k || '-1', ta, NULL, xb),
    ('cn-' || k || '-2', ta, yb, NULL);

  -- c1
  PERFORM pg_temp.as_user(oa);
  EXECUTE 'SET LOCAL ROLE authenticated';
  SELECT string_agg(name, ',' ORDER BY name) INTO got FROM public.get_cashier_names(ARRAY[sa, xb, yb, zb, ob]);
  EXECUTE 'RESET ROLE';
  IF got IS DISTINCT FROM 'SA,XB,YB' THEN
    RAISE EXCEPTION 'FAIL c1: owner of A got [%], want [SA,XB,YB]', got;
  END IF;
  ok := ok || 'c1 staff + rep + booker of an A bill named; others not'::text;

  -- c2
  PERFORM pg_temp.as_user(ob);
  EXECUTE 'SET LOCAL ROLE authenticated';
  SELECT string_agg(name, ',' ORDER BY name) INTO got FROM public.get_cashier_names(ARRAY[sa, oa]);
  IF got IS NOT NULL THEN
    EXECUTE 'RESET ROLE';
    RAISE EXCEPTION 'FAIL c2: owner of B got [%] for shop A''s people', got;
  END IF;
  SELECT string_agg(name, ',' ORDER BY name) INTO got FROM public.get_cashier_names(ARRAY[xb]);
  EXECUTE 'RESET ROLE';
  IF got IS DISTINCT FROM 'XB' THEN
    RAISE EXCEPTION 'FAIL c2: owner of B got [%] for own staff, want [XB]', got;
  END IF;
  ok := ok || 'c2 another shop gets nothing; own staff named'::text;

  -- c3
  PERFORM pg_temp.as_user(gen_random_uuid()::text);
  EXECUTE 'SET LOCAL ROLE authenticated';
  SELECT string_agg(name, ',') INTO got FROM public.get_cashier_names(ARRAY[sa, xb, yb, oa, ob]);
  EXECUTE 'RESET ROLE';
  IF got IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL c3: a sign-in with no users row got [%]', got;
  END IF;
  ok := ok || 'c3 no users row -> nothing'::text;

  -- c4
  IF (SELECT count(*) FROM pg_proc WHERE proname = 'get_cashier_names' AND pronamespace = 'public'::regnamespace) <> 1 THEN
    RAISE EXCEPTION 'FAIL c4: not one signature';
  END IF;
  IF (SELECT provolatile::text || '|' || prosecdef::text || '|' || COALESCE(proconfig::text, '')
        FROM pg_proc WHERE oid = to_regprocedure('public.get_cashier_names(text[])')) <> 's|true|{search_path=public}' THEN
    RAISE EXCEPTION 'FAIL c4: volatility / SECURITY DEFINER / settings changed';
  END IF;
  IF has_function_privilege('anon', 'public.get_cashier_names(text[])', 'EXECUTE')
     OR NOT has_function_privilege('authenticated', 'public.get_cashier_names(text[])', 'EXECUTE') THEN
    RAISE EXCEPTION 'FAIL c4: grants wrong';
  END IF;
  ok := ok || 'c4 one signature, STABLE definer, anon refused'::text;

  RAISE EXCEPTION 'ALL OK (rolled back, % checks): %', cardinality(ok), array_to_string(ok, ' || ');
END
$t$;
