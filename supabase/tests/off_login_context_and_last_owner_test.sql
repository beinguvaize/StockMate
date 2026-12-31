-- ==============================================================
-- Off login gets no context; a shop keeps one active owner (20270213)
-- ==============================================================
-- One DO block ending in RAISE EXCEPTION ('ALL OK ...' or 'FAIL ...'), so
-- nothing persists. Throwaway shops, fresh ids every run. Needs
-- get_my_tenant_context() present (on DEV it is created from the prod
-- definition first). Run: supabase db query --linked -f <this file>.
--
--   g1  get_my_tenant_context: an off and a removed login get NULL; an
--       active login gets its user and shop
--   g2  get_my_tenant_context keeps VOLATILE, SECURITY DEFINER,
--       search_path=public and its grants
--   l1  the only active owner cannot switch themself off, soft-delete or
--       delete their login (USERS_LAST_OWNER); the row is unchanged
--   l2  with a second active owner the first may go off; then the second is
--       the last and is refused
--   l3  staff go off freely; an off owner can be re-activated
--   l4  stands aside: no signed-in user (service role, cron, SQL), restore,
--       a platform admin, a shop being deleted
--   l5  the trigger fires before the platform-admin guard and plan triggers
--   l6  taking OWNER out of the roles: refused for the last owner, allowed
--       for one of two; moving the last owner to another shop: refused
--       (signed in, RLS bypassed, so the trigger itself is what refuses)

CREATE OR REPLACE FUNCTION pg_temp.as_user(p_u text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('sub', p_u, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', p_u, true);
END $$;
CREATE OR REPLACE FUNCTION pg_temp.no_user() RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claims', '', true);
  PERFORM set_config('request.jwt.claim.sub', '', true);
END $$;
-- Run one statement as p_u through RLS; returns the error text or NULL.
CREATE OR REPLACE FUNCTION pg_temp.try_as(p_u text, p_sql text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE err text;
BEGIN
  PERFORM pg_temp.as_user(p_u);
  EXECUTE 'SET LOCAL ROLE authenticated';
  BEGIN EXECUTE p_sql; EXCEPTION WHEN OTHERS THEN err := SQLERRM; END;
  EXECUTE 'RESET ROLE';
  RETURN err;
END $$;
-- Run one statement signed in as p_u but WITHOUT RLS (table owner), so only
-- the trigger can refuse it; returns the error text or NULL.
CREATE OR REPLACE FUNCTION pg_temp.try_signed(p_u text, p_sql text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE err text;
BEGIN
  PERFORM pg_temp.as_user(p_u);
  BEGIN EXECUTE p_sql; EXCEPTION WHEN OTHERS THEN err := SQLERRM; END;
  RETURN err;
END $$;
CREATE OR REPLACE FUNCTION pg_temp.ctx(p_u text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE j jsonb;
BEGIN
  PERFORM pg_temp.as_user(p_u);
  EXECUTE 'SET LOCAL ROLE authenticated';
  j := public.get_my_tenant_context();
  EXECUTE 'RESET ROLE';
  RETURN j;
END $$;
CREATE OR REPLACE FUNCTION pg_temp.mkshop(k text, n_owners int) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE t uuid := gen_random_uuid(); o1 text := gen_random_uuid()::text; o2 text := gen_random_uuid()::text; s text := gen_random_uuid()::text;
BEGIN
  INSERT INTO public.tenants (id, name, slug, plan, plan_paid_until)
  VALUES (t, 'Owner test ' || k, lower('owner-test-' || k), 'ENTERPRISE', now() + interval '30 days');
  INSERT INTO public.users (id, name, tenant_id, roles, status) VALUES (o1, 'owner 1', t, ARRAY['OWNER'], 'ACTIVE'), (s, 'staff', t, ARRAY['STAFF'], 'ACTIVE');
  IF n_owners > 1 THEN INSERT INTO public.users (id, name, tenant_id, roles, status) VALUES (o2, 'owner 2', t, ARRAY['OWNER'], 'ACTIVE'); END IF;
  RETURN jsonb_build_object('t', t, 'o1', o1, 'o2', o2, 's', s);
END $$;

DO $t$
DECLARE
  tag text := substr(md5(gen_random_uuid()::text), 1, 6);
  a jsonb; b jsonb; c jsonb; d jsonb; e jsonb; f jsonb; g jsonb;
  ga text := gen_random_uuid()::text;
  j jsonb; err text; n int; r record;
  ok text[] := '{}';
BEGIN
  ALTER TABLE public.users DROP CONSTRAINT IF EXISTS users_status_allowed;  -- 20270248: this test stores other spellings; rolled back
  a := pg_temp.mkshop('A' || tag, 1);
  b := pg_temp.mkshop('B' || tag, 2);
  c := pg_temp.mkshop('C' || tag, 1);
  d := pg_temp.mkshop('D' || tag, 1);
  e := pg_temp.mkshop('E' || tag, 1);
  f := pg_temp.mkshop('F' || tag, 1);
  g := pg_temp.mkshop('G' || tag, 2);
  INSERT INTO public.users (id, name, tenant_id, roles, status) VALUES (ga, 'admin', (a->>'t')::uuid, ARRAY['GLOBAL_ADMIN'], 'ACTIVE');

  -- g1
  j := pg_temp.ctx(a->>'s');
  IF j->'user'->>'id' IS DISTINCT FROM a->>'s' OR j->'tenant'->>'id' IS DISTINCT FROM a->>'t' THEN
    RAISE EXCEPTION 'FAIL g1: active login context %', j;
  END IF;
  UPDATE public.users SET status = ' Inactive' WHERE id = a->>'s';
  IF pg_temp.ctx(a->>'s') IS NOT NULL THEN RAISE EXCEPTION 'FAIL g1: off login still gets context'; END IF;
  UPDATE public.users SET status = 'ACTIVE', deleted_at = now() WHERE id = a->>'s';
  IF pg_temp.ctx(a->>'s') IS NOT NULL THEN RAISE EXCEPTION 'FAIL g1: removed login still gets context'; END IF;
  UPDATE public.users SET deleted_at = NULL WHERE id = a->>'s';
  IF pg_temp.ctx(a->>'s')->'tenant'->>'id' IS DISTINCT FROM a->>'t' THEN RAISE EXCEPTION 'FAIL g1: re-activated login has no context'; END IF;
  ok := ok || 'g1 get_my_tenant_context: off/removed NULL, active and re-activated get user + shop'::text;

  -- g2
  SELECT p.provolatile, p.prosecdef, p.proconfig::text AS cfg, p.proacl::text AS acl INTO r
    FROM pg_proc p WHERE p.pronamespace = 'public'::regnamespace AND p.proname = 'get_my_tenant_context';
  IF r.provolatile <> 'v' OR NOT r.prosecdef OR r.cfg <> '{search_path=public}'
     OR r.acl <> '{postgres=X/postgres,authenticated=X/postgres,service_role=X/postgres}' THEN
    RAISE EXCEPTION 'FAIL g2: get_my_tenant_context changed: %', row_to_json(r);
  END IF;
  ok := ok || 'g2 get_my_tenant_context: VOLATILE, SECURITY DEFINER, search_path, grants unchanged'::text;

  -- l1
  err := pg_temp.try_as(a->>'o1', format('UPDATE public.users SET status = %L WHERE id = %L', 'INACTIVE', a->>'o1'));
  IF err IS NULL OR err NOT LIKE 'USERS_LAST_OWNER:%' THEN RAISE EXCEPTION 'FAIL l1: switch off last owner: %', err; END IF;
  err := pg_temp.try_as(a->>'o1', format('UPDATE public.users SET deleted_at = now() WHERE id = %L', a->>'o1'));
  IF err IS NULL OR err NOT LIKE 'USERS_LAST_OWNER:%' THEN RAISE EXCEPTION 'FAIL l1: soft-delete last owner: %', err; END IF;
  err := pg_temp.try_as(a->>'o1', format('DELETE FROM public.users WHERE id = %L', a->>'o1'));
  IF err IS NULL OR err NOT LIKE 'USERS_LAST_OWNER:%' THEN RAISE EXCEPTION 'FAIL l1: delete last owner: %', err; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.users WHERE id = a->>'o1' AND status = 'ACTIVE' AND deleted_at IS NULL) THEN
    RAISE EXCEPTION 'FAIL l1: last owner row changed';
  END IF;
  ok := ok || 'l1 last active owner: switch off, soft delete, delete refused (USERS_LAST_OWNER), row unchanged'::text;

  -- l2
  err := pg_temp.try_as(b->>'o2', format('UPDATE public.users SET status = %L WHERE id = %L', 'INACTIVE', b->>'o1'));
  IF err IS NOT NULL OR NOT EXISTS (SELECT 1 FROM public.users WHERE id = b->>'o1' AND status = 'INACTIVE') THEN
    RAISE EXCEPTION 'FAIL l2: switching off one of two owners: %', err;
  END IF;
  err := pg_temp.try_as(b->>'o2', format('UPDATE public.users SET status = %L WHERE id = %L', 'INACTIVE', b->>'o2'));
  IF err IS NULL OR err NOT LIKE 'USERS_LAST_OWNER:%' THEN RAISE EXCEPTION 'FAIL l2: second owner now last: %', err; END IF;
  ok := ok || 'l2 one of two owners may go off; the remaining one is then refused'::text;

  -- l3
  err := pg_temp.try_as(a->>'o1', format('UPDATE public.users SET status = %L WHERE id = %L', 'INACTIVE', a->>'s'));
  IF err IS NOT NULL THEN RAISE EXCEPTION 'FAIL l3: staff switch-off refused: %', err; END IF;
  err := pg_temp.try_as(b->>'o2', format('UPDATE public.users SET status = %L WHERE id = %L', 'ACTIVE', b->>'o1'));
  IF err IS NOT NULL OR NOT EXISTS (SELECT 1 FROM public.users WHERE id = b->>'o1' AND status = 'ACTIVE') THEN
    RAISE EXCEPTION 'FAIL l3: re-activating an owner: %', err;
  END IF;
  ok := ok || 'l3 staff go off freely; an off owner can be re-activated'::text;

  -- l6
  err := pg_temp.try_as(f->>'o1', format('UPDATE public.users SET roles = ARRAY[%L] WHERE id = %L', 'STAFF', f->>'o1'));
  IF err IS NULL OR err NOT LIKE 'USERS_LAST_OWNER:%' THEN RAISE EXCEPTION 'FAIL l6: OWNER taken from last owner: %', err; END IF;
  err := pg_temp.try_signed(f->>'o1', format('UPDATE public.users SET roles = ARRAY[%L] WHERE id = %L', 'STAFF', f->>'o1'));
  IF err IS NULL OR err NOT LIKE 'USERS_LAST_OWNER:%' THEN RAISE EXCEPTION 'FAIL l6: OWNER taken from last owner (no RLS): %', err; END IF;
  err := pg_temp.try_signed(f->>'o1', format('UPDATE public.users SET tenant_id = %L WHERE id = %L', a->>'t', f->>'o1'));
  IF err IS NULL OR err NOT LIKE 'USERS_LAST_OWNER:%' THEN RAISE EXCEPTION 'FAIL l6: last owner moved shop: %', err; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.users WHERE id = f->>'o1' AND roles = ARRAY['OWNER'] AND tenant_id = (f->>'t')::uuid) THEN
    RAISE EXCEPTION 'FAIL l6: last owner row changed';
  END IF;
  err := pg_temp.try_as(g->>'o2', format('UPDATE public.users SET roles = ARRAY[%L] WHERE id = %L', 'STAFF', g->>'o1'));
  IF err IS NOT NULL OR NOT EXISTS (SELECT 1 FROM public.users WHERE id = g->>'o1' AND roles = ARRAY['STAFF']) THEN
    RAISE EXCEPTION 'FAIL l6: OWNER taken from one of two owners: %', err;
  END IF;
  err := pg_temp.try_as(g->>'o2', format('UPDATE public.users SET roles = ARRAY[%L, %L] WHERE id = %L', 'OWNER', 'ADMIN', g->>'o2'));
  IF err IS NOT NULL THEN RAISE EXCEPTION 'FAIL l6: last owner keeping OWNER refused: %', err; END IF;
  ok := ok || 'l6 OWNER removed / shop moved: refused for the last owner, allowed for one of two'::text;

  -- l4: no signed-in user
  PERFORM pg_temp.no_user();
  UPDATE public.users SET status = 'INACTIVE' WHERE id = c->>'o1';
  -- restore
  PERFORM pg_temp.as_user(d->>'o1');
  PERFORM set_config('app.restoring', 'on', true);
  UPDATE public.users SET deleted_at = now() WHERE id = d->>'o1';
  PERFORM set_config('app.restoring', '', true);
  -- platform admin (the trigger only: the users RLS update policy has no
  -- platform-admin path, so this runs signed in as the admin, without RLS)
  PERFORM pg_temp.as_user(ga);
  err := NULL;
  BEGIN
    UPDATE public.users SET status = 'INACTIVE' WHERE id = e->>'o1';
  EXCEPTION WHEN OTHERS THEN err := SQLERRM; END;
  IF err IS NOT NULL THEN RAISE EXCEPTION 'FAIL l4: platform admin refused: %', err; END IF;
  -- a shop being deleted: its owner login can go
  PERFORM pg_temp.no_user();
  UPDATE public.tenants SET deleted_at = now() WHERE id = (a->>'t')::uuid;
  err := pg_temp.try_as(a->>'o1', format('UPDATE public.users SET deleted_at = now() WHERE id = %L', a->>'o1'));
  PERFORM pg_temp.no_user();
  IF NOT EXISTS (SELECT 1 FROM public.users WHERE id = c->>'o1' AND status = 'INACTIVE')
     OR NOT EXISTS (SELECT 1 FROM public.users WHERE id = d->>'o1' AND deleted_at IS NOT NULL)
     OR NOT EXISTS (SELECT 1 FROM public.users WHERE id = e->>'o1' AND status = 'INACTIVE') THEN
    RAISE EXCEPTION 'FAIL l4: a stand-aside path was refused';
  END IF;
  IF err IS NOT NULL AND err LIKE 'USERS_LAST_OWNER:%' THEN RAISE EXCEPTION 'FAIL l4: owner of a deleted shop refused'; END IF;
  -- whole shop removal with no signed-in user (hard delete)
  DELETE FROM public.users WHERE tenant_id = (c->>'t')::uuid;
  GET DIAGNOSTICS n = ROW_COUNT;
  IF n <> 2 THEN RAISE EXCEPTION 'FAIL l4: whole-shop login delete removed % rows', n; END IF;
  ok := ok || 'l4 stands aside for no signed-in user, restore, platform admin, a deleted shop'::text;

  -- l5
  SELECT array_agg(tgname::text ORDER BY tgname) INTO r FROM pg_trigger
   WHERE tgrelid = 'public.users'::regclass AND NOT tgisinternal
     AND tgname IN ('trg_users_last_owner_guard', 'trg_users_platform_admin_guard', 'trg_zy_plan_lock', 'trg_zz_plan_user_cap');
  IF r.array_agg::text <> '{trg_users_last_owner_guard,trg_users_platform_admin_guard,trg_zy_plan_lock,trg_zz_plan_user_cap}' THEN
    RAISE EXCEPTION 'FAIL l5: trigger order %', r.array_agg;
  END IF;
  ok := ok || 'l5 fires before the platform-admin guard and plan triggers'::text;

  RAISE EXCEPTION 'ALL OK (rolled back): %', array_to_string(ok, ' | ');
END $t$;
