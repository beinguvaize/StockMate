-- ==============================================================
-- Platform admin access only from a platform admin or the service role
-- (20270208)
-- ==============================================================
-- One DO block ending in RAISE EXCEPTION ('ALL OK ...' or 'FAIL ...'), so
-- nothing persists. Fresh throwaway shops and ids every run.
-- Run on DEV over MCP execute_sql, or: supabase db query --linked -f <this file>
-- Without 20270208, u1 fails (the owner's row gets GLOBAL_ADMIN).
--
-- Shop A: owner OA, staff SA, a Users-edit login MA, platform admin GA.
--   u1  OA adds GLOBAL_ADMIN to own row: refused (42501), row unchanged
--   u2  OA inserts a new login with GLOBAL_ADMIN: refused, no row
--   u3  OA cannot take GLOBAL_ADMIN off GA's row, nor delete it
--   u4  OA cannot change a login's id (own or staff's)
--   u5  MA (Users edit, not owner) cannot give itself OWNER
--   u6  kept: OA edits SA (STAFF -> CUSTOM + permissions, then OWNER),
--       inserts and deletes a STAFF login; MA edits a STAFF login
--   u7  GA can give and take GLOBAL_ADMIN on a row of its shop
--   u8  the service role can give GLOBAL_ADMIN (insert and update)
--   u9  app.restoring = 'on' is no way round it
--   u10 restore never writes users (excluded from shop backups,
--       _restore_from does not name it); operator session (no JWT) can grant
--   u11 trigger present, guard function not executable by clients

CREATE OR REPLACE FUNCTION pg_temp.as_user(p_u text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('sub', p_u, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', p_u, true);
  PERFORM set_config('request.jwt.claim.role', 'authenticated', true);
END $$;
CREATE OR REPLACE FUNCTION pg_temp.as_service() RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('role', 'service_role')::text, true);
  PERFORM set_config('request.jwt.claim.sub', '', true);
  PERFORM set_config('request.jwt.claim.role', 'service_role', true);
END $$;
CREATE OR REPLACE FUNCTION pg_temp.as_nobody() RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claims', '', true);
  PERFORM set_config('request.jwt.claim.sub', '', true);
  PERFORM set_config('request.jwt.claim.role', '', true);
END $$;

DO $t$
DECLARE
  k  text := substr(md5(gen_random_uuid()::text), 1, 8);
  ta uuid := gen_random_uuid();
  oa text := gen_random_uuid()::text; sa text := gen_random_uuid()::text;
  ma text := gen_random_uuid()::text; ga text := gen_random_uuid()::text;
  nx text := gen_random_uuid()::text; ny text := gen_random_uuid()::text; nz text := gen_random_uuid()::text;
  st text; n bigint; got text;
  ok text[] := '{}';
BEGIN
  INSERT INTO public.tenants (id, name, slug, plan, plan_paid_until)
  VALUES (ta, 'role test ' || k, 'role-test-' || k, 'ENTERPRISE', now() + interval '30 days');
  INSERT INTO public.users (id, name, email, tenant_id, roles, permissions) VALUES
    (oa, 'OA', 'oa-' || k || '@example.test', ta, ARRAY['OWNER', 'STAFF'], '{}'),
    (sa, 'SA', 'sa-' || k || '@example.test', ta, ARRAY['STAFF'], '{}'),
    (ma, 'MA', 'ma-' || k || '@example.test', ta, ARRAY['CUSTOM'], '{"users": {"edit": true, "view": true}}'),
    (ga, 'GA', 'ga-' || k || '@example.test', ta, ARRAY['GLOBAL_ADMIN', 'OWNER'], '{}');

  -- u1
  st := NULL;
  PERFORM pg_temp.as_user(oa);
  EXECUTE 'SET LOCAL ROLE authenticated';
  BEGIN
    UPDATE public.users SET roles = ARRAY['OWNER', 'STAFF', 'GLOBAL_ADMIN'] WHERE id = oa;
  EXCEPTION WHEN OTHERS THEN st := SQLSTATE; END;
  EXECUTE 'RESET ROLE';
  IF st IS DISTINCT FROM '42501' OR (SELECT roles FROM public.users WHERE id = oa) @> ARRAY['GLOBAL_ADMIN'] THEN
    RAISE EXCEPTION 'FAIL u1: owner self-promotion: sqlstate %, roles now %', st, (SELECT roles FROM public.users WHERE id = oa);
  END IF;
  ok := ok || 'u1 owner cannot give own row GLOBAL_ADMIN'::text;

  -- u2
  st := NULL;
  PERFORM pg_temp.as_user(oa);
  EXECUTE 'SET LOCAL ROLE authenticated';
  BEGIN
    INSERT INTO public.users (id, name, email, tenant_id, roles) VALUES (nx, 'NX', 'nx-' || k || '@example.test', ta, ARRAY['GLOBAL_ADMIN']);
  EXCEPTION WHEN OTHERS THEN st := SQLSTATE; END;
  EXECUTE 'RESET ROLE';
  IF st IS DISTINCT FROM '42501' OR EXISTS (SELECT 1 FROM public.users WHERE id = nx) THEN
    RAISE EXCEPTION 'FAIL u2: owner insert with GLOBAL_ADMIN: sqlstate %', st;
  END IF;
  ok := ok || 'u2 owner cannot insert a GLOBAL_ADMIN login'::text;

  -- u3
  PERFORM pg_temp.as_user(oa);
  EXECUTE 'SET LOCAL ROLE authenticated';
  BEGIN UPDATE public.users SET roles = ARRAY['OWNER'] WHERE id = ga; EXCEPTION WHEN OTHERS THEN NULL; END;
  BEGIN DELETE FROM public.users WHERE id = ga; EXCEPTION WHEN OTHERS THEN NULL; END;
  BEGIN UPDATE public.users SET name = 'renamed' WHERE id = ga; EXCEPTION WHEN OTHERS THEN NULL; END;
  EXECUTE 'RESET ROLE';
  IF (SELECT roles::text || '|' || name FROM public.users WHERE id = ga) IS DISTINCT FROM '{GLOBAL_ADMIN,OWNER}|GA' THEN
    RAISE EXCEPTION 'FAIL u3: platform admin row now %', (SELECT roles::text || '|' || name FROM public.users WHERE id = ga);
  END IF;
  ok := ok || 'u3 owner cannot demote, delete or edit the platform admin row'::text;

  -- u4
  FOR got IN SELECT unnest(ARRAY[oa, sa]) LOOP
    st := NULL;
    PERFORM pg_temp.as_user(oa);
    EXECUTE 'SET LOCAL ROLE authenticated';
    BEGIN
      UPDATE public.users SET id = ny WHERE id = got;
    EXCEPTION WHEN OTHERS THEN st := SQLSTATE; END;
    EXECUTE 'RESET ROLE';
    IF st IS DISTINCT FROM '42501' OR EXISTS (SELECT 1 FROM public.users WHERE id = ny) THEN
      RAISE EXCEPTION 'FAIL u4: id change of % allowed (sqlstate %)', CASE got WHEN oa THEN 'own row' ELSE 'staff row' END, st;
    END IF;
  END LOOP;
  ok := ok || 'u4 a login''s id cannot be changed'::text;

  -- u5
  st := NULL;
  PERFORM pg_temp.as_user(ma);
  EXECUTE 'SET LOCAL ROLE authenticated';
  BEGIN
    UPDATE public.users SET roles = ARRAY['OWNER'] WHERE id = ma;
  EXCEPTION WHEN OTHERS THEN st := SQLSTATE; END;
  EXECUTE 'RESET ROLE';
  IF (SELECT roles FROM public.users WHERE id = ma) && ARRAY['OWNER', 'GLOBAL_ADMIN'] THEN
    RAISE EXCEPTION 'FAIL u5: Users-edit login gave itself OWNER (sqlstate %)', st;
  END IF;
  ok := ok || 'u5 a Users-edit login cannot give itself OWNER'::text;

  -- u6 kept
  PERFORM pg_temp.as_user(oa);
  EXECUTE 'SET LOCAL ROLE authenticated';
  UPDATE public.users SET roles = ARRAY['CUSTOM'], permissions = '{"sales": {"view": true}}' WHERE id = sa;
  UPDATE public.users SET roles = ARRAY['OWNER'] WHERE id = sa;
  INSERT INTO public.users (id, name, email, tenant_id, roles) VALUES (nz, 'NZ', 'nz-' || k || '@example.test', ta, ARRAY['STAFF']);
  EXECUTE 'RESET ROLE';
  PERFORM pg_temp.as_user(ma);
  EXECUTE 'SET LOCAL ROLE authenticated';
  UPDATE public.users SET name = 'NZ2' WHERE id = nz;
  EXECUTE 'RESET ROLE';
  PERFORM pg_temp.as_user(oa);
  EXECUTE 'SET LOCAL ROLE authenticated';
  DELETE FROM public.users WHERE id = nz;
  EXECUTE 'RESET ROLE';
  IF (SELECT roles::text || '|' || permissions::text FROM public.users WHERE id = sa) IS DISTINCT FROM '{OWNER}|{"sales": {"view": true}}' THEN
    RAISE EXCEPTION 'FAIL u6: owner edit of staff gave %', (SELECT roles::text || '|' || permissions::text FROM public.users WHERE id = sa);
  END IF;
  IF EXISTS (SELECT 1 FROM public.users WHERE id = nz AND deleted_at IS NULL) THEN
    RAISE EXCEPTION 'FAIL u6: owner could not delete a STAFF login';
  END IF;
  ok := ok || 'u6 owner edits roles and permissions, grants OWNER, adds and deletes staff; Users-edit login edits staff'::text;

  -- u7
  PERFORM pg_temp.as_user(ga);
  EXECUTE 'SET LOCAL ROLE authenticated';
  UPDATE public.users SET roles = ARRAY['STAFF', 'GLOBAL_ADMIN'] WHERE id = ma;
  GET DIAGNOSTICS n = ROW_COUNT;
  UPDATE public.users SET roles = ARRAY['STAFF'] WHERE id = ma;
  EXECUTE 'RESET ROLE';
  IF n <> 1 OR (SELECT roles FROM public.users WHERE id = ma) IS DISTINCT FROM ARRAY['STAFF'] THEN
    RAISE EXCEPTION 'FAIL u7: platform admin grant/remove: % row(s), roles now %', n, (SELECT roles FROM public.users WHERE id = ma);
  END IF;
  ok := ok || 'u7 platform admin gives and takes GLOBAL_ADMIN'::text;

  -- u8
  PERFORM pg_temp.as_service();
  EXECUTE 'SET LOCAL ROLE service_role';
  INSERT INTO public.users (id, name, email, tenant_id, roles) VALUES (nx, 'NX', 'nx-' || k || '@example.test', ta, ARRAY['GLOBAL_ADMIN']);
  UPDATE public.users SET roles = ARRAY['STAFF', 'GLOBAL_ADMIN'] WHERE id = ma;
  EXECUTE 'RESET ROLE';
  IF NOT EXISTS (SELECT 1 FROM public.users WHERE id = nx AND roles @> ARRAY['GLOBAL_ADMIN'])
     OR NOT (SELECT roles FROM public.users WHERE id = ma) @> ARRAY['GLOBAL_ADMIN'] THEN
    RAISE EXCEPTION 'FAIL u8: service role could not grant';
  END IF;
  ok := ok || 'u8 service role grants (insert and update)'::text;

  -- u9
  st := NULL;
  PERFORM pg_temp.as_user(oa);
  PERFORM set_config('app.restoring', 'on', true);
  EXECUTE 'SET LOCAL ROLE authenticated';
  BEGIN
    UPDATE public.users SET roles = ARRAY['OWNER', 'GLOBAL_ADMIN'] WHERE id = oa;
  EXCEPTION WHEN OTHERS THEN st := SQLSTATE; END;
  EXECUTE 'RESET ROLE';
  PERFORM set_config('app.restoring', '', true);
  IF st IS DISTINCT FROM '42501' OR (SELECT roles FROM public.users WHERE id = oa) @> ARRAY['GLOBAL_ADMIN'] THEN
    RAISE EXCEPTION 'FAIL u9: app.restoring let the owner through (sqlstate %)', st;
  END IF;
  ok := ok || 'u9 app.restoring is no way round'::text;

  -- u10
  IF NOT ('users' = ANY (public.shop_backup_excluded()))
     OR EXISTS (SELECT 1 FROM public.shop_backup_tables() WHERE table_name = 'users')
     OR (SELECT prosrc ~ '\musers\M' FROM pg_proc WHERE proname = '_restore_from' AND pronamespace = 'public'::regnamespace) THEN
    RAISE EXCEPTION 'FAIL u10: users is part of shop backup / restore';
  END IF;
  PERFORM pg_temp.as_nobody();
  UPDATE public.users SET roles = ARRAY['OWNER', 'GLOBAL_ADMIN'] WHERE id = sa;
  IF NOT (SELECT roles FROM public.users WHERE id = sa) @> ARRAY['GLOBAL_ADMIN'] THEN
    RAISE EXCEPTION 'FAIL u10: operator session could not grant';
  END IF;
  ok := ok || 'u10 restore never writes users; operator session grants'::text;

  -- u11
  IF NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgrelid = 'public.users'::regclass
                   AND tgname = 'trg_users_platform_admin_guard' AND tgenabled = 'O')
     OR has_function_privilege('authenticated', 'public._users_platform_admin_guard()', 'EXECUTE')
     OR has_function_privilege('anon', 'public._users_platform_admin_guard()', 'EXECUTE') THEN
    RAISE EXCEPTION 'FAIL u11: trigger / grants';
  END IF;
  ok := ok || 'u11 trigger on, guard function not executable by clients'::text;

  RAISE EXCEPTION 'ALL OK (rolled back, % checks): %', cardinality(ok), array_to_string(ok, ' || ');
END
$t$;
