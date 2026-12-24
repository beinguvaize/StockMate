-- ==============================================================
-- 20270216: profiles / attendance and the off owner in billing
-- ==============================================================
-- One DO block ending in RAISE EXCEPTION, so nothing persists.
--   p1  a login with a profiles row cannot set its tenant_id (or id, roles,
--       status); may still change its name; anon has no grant at all
--   p2  even with profiles.tenant_id pointing at another shop, that shop's
--       attendance is not visible or writable (legacy policy gone);
--       an active login still reads its own shop's attendance
--   b1  _billing_owner_tenant: active owner passes, switched-off owner and
--       staff are refused (NOT_OWNER)

CREATE OR REPLACE FUNCTION pg_temp.as_user(p_u text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('sub', p_u, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', p_u, true);
END $$;
CREATE OR REPLACE FUNCTION pg_temp.try_as(p_u text, p_sql text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE err text;
BEGIN
  PERFORM pg_temp.as_user(p_u);
  EXECUTE 'SET LOCAL ROLE authenticated';
  BEGIN EXECUTE p_sql; EXCEPTION WHEN OTHERS THEN err := SQLERRM; END;
  EXECUTE 'RESET ROLE';
  RETURN err;
END $$;
CREATE OR REPLACE FUNCTION pg_temp.count_as(p_u text, p_sql text) RETURNS bigint LANGUAGE plpgsql AS $$
DECLARE n bigint;
BEGIN
  PERFORM pg_temp.as_user(p_u);
  EXECUTE 'SET LOCAL ROLE authenticated';
  EXECUTE p_sql INTO n;
  EXECUTE 'RESET ROLE';
  RETURN n;
END $$;

DO $t$
DECLARE
  tag text := substr(md5(gen_random_uuid()::text), 1, 6);
  ta uuid := gen_random_uuid(); tb uuid := gen_random_uuid();
  x uuid := gen_random_uuid();           -- a login with a profiles row, no users row
  oa text := gen_random_uuid()::text; ob text := gen_random_uuid()::text; sa text := gen_random_uuid()::text;
  err text; n bigint; ok text[] := '{}';
BEGIN
  ALTER TABLE public.users DROP CONSTRAINT IF EXISTS users_status_allowed;  -- 20270248: this test stores other spellings; rolled back
  INSERT INTO public.tenants (id, name, slug, plan, plan_paid_until) VALUES
    (ta, 'Prof test A ' || tag, 'prof-test-a-' || tag, 'ENTERPRISE', now() + interval '30 days'),
    (tb, 'Prof test B ' || tag, 'prof-test-b-' || tag, 'ENTERPRISE', now() + interval '30 days');
  INSERT INTO public.users (id, name, tenant_id, roles, status) VALUES
    (oa, 'owner a', ta, ARRAY['OWNER'], 'ACTIVE'), (sa, 'staff a', ta, ARRAY['STAFF'], 'ACTIVE'),
    (ob, 'owner b', tb, ARRAY['OWNER'], 'ACTIVE');
  INSERT INTO auth.users (id, email, aud, role) VALUES (x, 'prof-' || tag || '@example.test', 'authenticated', 'authenticated');
  INSERT INTO public.profiles (id, name, tenant_id) VALUES (x, 'x', ta);
  INSERT INTO public.attendance (tenant_id, employee_id) VALUES (ta, 'e-a'), (tb, 'e-b');

  -- p1
  err := pg_temp.try_as(x::text, format('UPDATE public.profiles SET tenant_id = %L WHERE id = %L', tb, x));
  IF err IS NULL OR err NOT LIKE 'permission denied%' THEN RAISE EXCEPTION 'FAIL p1: tenant_id change: %', err; END IF;
  err := pg_temp.try_as(x::text, format('UPDATE public.profiles SET roles = ARRAY[%L], status = %L WHERE id = %L', 'OWNER', 'ACTIVE', x));
  IF err IS NULL OR err NOT LIKE 'permission denied%' THEN RAISE EXCEPTION 'FAIL p1: roles/status change: %', err; END IF;
  err := pg_temp.try_as(x::text, format('UPDATE public.profiles SET name = %L WHERE id = %L', 'renamed', x));
  IF err IS NOT NULL OR NOT EXISTS (SELECT 1 FROM public.profiles WHERE id = x AND name = 'renamed') THEN
    RAISE EXCEPTION 'FAIL p1: own name change: %', err;
  END IF;
  err := pg_temp.try_as(x::text, format('INSERT INTO public.profiles (id, name, tenant_id) VALUES (gen_random_uuid(), %L, %L)', 'y', tb));
  IF err IS NULL THEN RAISE EXCEPTION 'FAIL p1: insert allowed'; END IF;
  IF has_table_privilege('anon', 'public.profiles', 'SELECT') OR has_table_privilege('anon', 'public.profiles', 'UPDATE')
     OR has_table_privilege('anon', 'public.profiles', 'INSERT') OR has_table_privilege('anon', 'public.profiles', 'DELETE') THEN
    RAISE EXCEPTION 'FAIL p1: anon still holds a grant on profiles';
  END IF;
  ok := ok || 'p1 profiles: tenant_id/roles/status/insert refused, own name allowed, anon has no grant'::text;

  -- p2: the service moves x's profile to shop B (what the hole let x do itself)
  UPDATE public.profiles SET tenant_id = tb WHERE id = x;
  n := pg_temp.count_as(x::text, format('SELECT count(*) FROM public.attendance WHERE tenant_id = %L', tb));
  IF n <> 0 THEN RAISE EXCEPTION 'FAIL p2: profile-only login sees % attendance rows of another shop', n; END IF;
  err := pg_temp.try_as(x::text, format('INSERT INTO public.attendance (tenant_id, employee_id) VALUES (%L, %L)', tb, 'e-x'));
  IF err IS NULL THEN RAISE EXCEPTION 'FAIL p2: profile-only login wrote attendance into another shop'; END IF;
  n := pg_temp.count_as(sa, format('SELECT count(*) FROM public.attendance WHERE tenant_id = %L', ta));
  IF n <> 1 THEN RAISE EXCEPTION 'FAIL p2: own shop attendance reads % rows', n; END IF;
  IF EXISTS (SELECT 1 FROM pg_policies WHERE tablename = 'attendance' AND policyname = 'tenant_isolation') THEN
    RAISE EXCEPTION 'FAIL p2: legacy policy still there';
  END IF;
  ok := ok || 'p2 attendance: another shop invisible and unwritable via profiles; own shop still read'::text;

  -- b1
  IF public._billing_owner_tenant(oa::uuid) IS DISTINCT FROM ta THEN RAISE EXCEPTION 'FAIL b1: active owner'; END IF;
  -- as the service (no signed-in user): the last-owner guard stands aside
  PERFORM set_config('request.jwt.claims', '', true);
  PERFORM set_config('request.jwt.claim.sub', '', true);
  UPDATE public.users SET status = ' inactive' WHERE id = oa;
  BEGIN
    PERFORM public._billing_owner_tenant(oa::uuid);
    RAISE EXCEPTION 'FAIL b1: off owner passed';
  EXCEPTION WHEN raise_exception THEN
    GET STACKED DIAGNOSTICS err = PG_EXCEPTION_HINT;
    IF err IS DISTINCT FROM 'NOT_OWNER' THEN RAISE EXCEPTION 'FAIL b1: off owner: hint %', err; END IF;
  END;
  BEGIN
    PERFORM public._billing_owner_tenant(sa::uuid);
    RAISE EXCEPTION 'FAIL b1: staff passed';
  EXCEPTION WHEN raise_exception THEN
    GET STACKED DIAGNOSTICS err = PG_EXCEPTION_HINT;
    IF err IS DISTINCT FROM 'NOT_OWNER' THEN RAISE EXCEPTION 'FAIL b1: staff: hint %', err; END IF;
  END;
  ok := ok || 'b1 _billing_owner_tenant: active owner passes; off owner and staff NOT_OWNER'::text;

  RAISE EXCEPTION 'ALL OK (rolled back): %', array_to_string(ok, ' | ');
END $t$;
