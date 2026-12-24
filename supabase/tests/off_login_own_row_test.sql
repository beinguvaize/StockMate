-- ==============================================================
-- Off and removed logins cannot read their own row (20270247)
-- ==============================================================
-- One DO block ending in RAISE EXCEPTION ('ALL OK ...' or 'FAIL ...'), so
-- nothing persists. Throwaway shop, fresh ids. Runs on either shape of
-- users.tenant_select (with the own-row clause, or without it as on DEV).
--   w1 active owner, staff, ON_LEAVE and NULL-status logins: own row, shop row
--   w2 off staff, off owner, removed staff, removed owner, ' inactive ':
--      0 users rows, 0 tenants rows, 0 rows in the van and vehicle tables
--   w3 my_login_state still answers OFF / REMOVED / ACTIVE
--   w4 switched on again: reads both rows at once
--   w5 active global admin sees more than one shop; switched off sees none

DO $t$
DECLARE
  k text := 'OR' || substr(md5(clock_timestamp()::text || random()::text), 1, 8);
  ta uuid := gen_random_uuid();
  o1 text := gen_random_uuid()::text; o2 text := gen_random_uuid()::text; o3 text := gen_random_uuid()::text;
  s1 text := gen_random_uuid()::text; s2 text := gen_random_uuid()::text; s3 text := gen_random_uuid()::text;
  s4 text := gen_random_uuid()::text; s5 text := gen_random_uuid()::text; s6 text := gen_random_uuid()::text;
  ga text := gen_random_uuid()::text;
  x text; me int; shops int; vans int; st text; ok text[] := '{}';
BEGIN
  ALTER TABLE public.users DROP CONSTRAINT IF EXISTS users_status_allowed;  -- 20270248: this test stores other spellings; rolled back
  INSERT INTO public.tenants (id, name, slug, plan, plan_paid_until)
  VALUES (ta, 'Own row ' || k, lower('own-row-' || k), 'ENTERPRISE', now() + interval '30 days');
  INSERT INTO public.users (id, name, tenant_id, roles, status, deleted_at) VALUES
    (o1, 'owner', ta, ARRAY['OWNER'], 'ACTIVE', NULL),
    (o2, 'owner off', ta, ARRAY['OWNER'], 'INACTIVE', NULL),
    (o3, 'owner removed', ta, ARRAY['OWNER'], 'ACTIVE', now()),
    (s1, 'staff', ta, ARRAY['STAFF'], 'ACTIVE', NULL),
    (s2, 'staff leave', ta, ARRAY['STAFF'], 'ON_LEAVE', NULL),
    (s3, 'staff null', ta, ARRAY['STAFF'], NULL, NULL),
    (s4, 'staff off', ta, ARRAY['STAFF'], 'INACTIVE', NULL),
    (s5, 'staff odd', ta, ARRAY['STAFF'], ' inactive ', NULL),
    (s6, 'staff removed', ta, ARRAY['STAFF'], 'ACTIVE', now()),
    (ga, 'admin', ta, ARRAY['GLOBAL_ADMIN'], 'ACTIVE', NULL);

  FOREACH x IN ARRAY ARRAY[o1, s1, s2, s3] LOOP
    PERFORM set_config('request.jwt.claims', json_build_object('sub', x, 'role', 'authenticated')::text, true);
    PERFORM set_config('request.jwt.claim.sub', x, true);
    EXECUTE 'SET LOCAL ROLE authenticated';
    SELECT count(*) INTO me FROM public.users WHERE id = x;
    SELECT count(*) INTO shops FROM public.tenants;
    EXECUTE 'RESET ROLE';
    IF me <> 1 OR shops <> 1 THEN RAISE EXCEPTION 'FAIL w1: active login % reads % own rows, % shops', x, me, shops; END IF;
  END LOOP;
  ok := ok || 'w1 active logins read own row and shop'::text;

  FOREACH x IN ARRAY ARRAY[o2, o3, s4, s5, s6] LOOP
    PERFORM set_config('request.jwt.claims', json_build_object('sub', x, 'role', 'authenticated')::text, true);
    PERFORM set_config('request.jwt.claim.sub', x, true);
    EXECUTE 'SET LOCAL ROLE authenticated';
    SELECT count(*) INTO me FROM public.users;
    SELECT count(*) INTO shops FROM public.tenants;
    SELECT (SELECT count(*) FROM public.van_damage_records) + (SELECT count(*) FROM public.van_trip_stock_log)
         + (SELECT count(*) FROM public.vehicle_locations) + (SELECT count(*) FROM public.vehicle_stock_movements) INTO vans;
    st := public.my_login_state();
    EXECUTE 'RESET ROLE';
    IF me <> 0 OR shops <> 0 OR vans <> 0 THEN
      RAISE EXCEPTION 'FAIL w2: off login (%) reads % users rows, % shops, % van rows',
        (SELECT name FROM public.users WHERE id = x), me, shops, vans;
    END IF;
    IF st <> (CASE WHEN x IN (o3, s6) THEN 'REMOVED' ELSE 'OFF' END) THEN RAISE EXCEPTION 'FAIL w3: my_login_state says %', st; END IF;
  END LOOP;
  ok := ok || 'w2 off and removed logins (owners too) read nothing'::text || 'w3 my_login_state still says OFF / REMOVED'::text;

  UPDATE public.users SET status = 'ACTIVE', deleted_at = NULL WHERE id IN (s4, s6);
  FOREACH x IN ARRAY ARRAY[s4, s6] LOOP
    PERFORM set_config('request.jwt.claims', json_build_object('sub', x, 'role', 'authenticated')::text, true);
    PERFORM set_config('request.jwt.claim.sub', x, true);
    EXECUTE 'SET LOCAL ROLE authenticated';
    SELECT count(*) INTO me FROM public.users WHERE id = x;
    SELECT count(*) INTO shops FROM public.tenants;
    st := public.my_login_state();
    EXECUTE 'RESET ROLE';
    IF me <> 1 OR shops <> 1 OR st <> 'ACTIVE' THEN RAISE EXCEPTION 'FAIL w4: switched-on login reads %, %, state %', me, shops, st; END IF;
  END LOOP;
  ok := ok || 'w4 switched on again: reads both'::text;

  PERFORM set_config('request.jwt.claims', json_build_object('sub', ga, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', ga, true);
  EXECUTE 'SET LOCAL ROLE authenticated';
  SELECT count(*) INTO shops FROM public.tenants;
  EXECUTE 'RESET ROLE';
  IF shops < 2 THEN RAISE EXCEPTION 'FAIL w5: active global admin sees % shops', shops; END IF;
  UPDATE public.users SET status = 'INACTIVE' WHERE id = ga;
  EXECUTE 'SET LOCAL ROLE authenticated';
  SELECT count(*) INTO shops FROM public.tenants;
  SELECT count(*) INTO me FROM public.users;
  EXECUTE 'RESET ROLE';
  IF shops <> 0 OR me <> 0 THEN RAISE EXCEPTION 'FAIL w5: off global admin sees % shops, % users', shops, me; END IF;
  ok := ok || 'w5 global admin: on sees shops, off sees nothing'::text;

  RAISE EXCEPTION 'ALL OK (rolled back): %', array_to_string(ok, ' | ');
END $t$;
