-- ==============================================================
-- my_login_state (20270214) and login_access_check (20270215)
-- ==============================================================
-- One DO block ending in RAISE EXCEPTION ('ALL OK ...' or 'FAIL ...'), so
-- nothing persists. Throwaway shops, fresh ids. As role authenticated with
-- JWT claims, as PostgREST does. Run: supabase db query --linked -f <this file>
--
--   s1  my_login_state: ACTIVE, OFF (' inactive '), REMOVED (wins over OFF),
--       NONE (no row, not signed in); anon cannot call it; no argument
--   a1  owner may end the sessions of an off or removed staff login, and
--       allow them again once it is back on
--   a2  refused: the row does not match (off of an active login, on of an
--       off one), another shop's login, own login, a platform admin, a
--       caller without the Users permission, an off caller, no caller
--   a3  an off owner whose shop has no other active owner: refused; with
--       another active owner: allowed

CREATE OR REPLACE FUNCTION pg_temp.as_user(p_u text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claims', CASE WHEN p_u IS NULL THEN '' ELSE json_build_object('sub', p_u, 'role', 'authenticated')::text END, true);
  PERFORM set_config('request.jwt.claim.sub', coalesce(p_u, ''), true);
END $$;
CREATE OR REPLACE FUNCTION pg_temp.state(p_u text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE s text;
BEGIN
  PERFORM pg_temp.as_user(p_u);
  EXECUTE 'SET LOCAL ROLE authenticated';
  s := public.my_login_state();
  EXECUTE 'RESET ROLE';
  RETURN s;
END $$;
-- login_access_check as p_caller: 'ok' or the hint of the refusal.
CREATE OR REPLACE FUNCTION pg_temp.chk(p_caller text, p_target text, p_state text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE h text; j jsonb;
BEGIN
  PERFORM pg_temp.as_user(p_caller);
  EXECUTE 'SET LOCAL ROLE authenticated';
  BEGIN
    j := public.login_access_check(p_target, p_state);
    h := CASE WHEN (j->>'ok')::boolean THEN 'ok' ELSE 'bad' END;
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS h = PG_EXCEPTION_HINT;
    h := coalesce(nullif(h, ''), 'error:' || SQLERRM);
  END;
  EXECUTE 'RESET ROLE';
  RETURN h;
END $$;

DO $t$
DECLARE
  tag text := substr(md5(gen_random_uuid()::text), 1, 6);
  ta uuid := gen_random_uuid(); tb uuid := gen_random_uuid();
  oa text := gen_random_uuid()::text; oa2 text := gen_random_uuid()::text; sa text := gen_random_uuid()::text;
  sv text := gen_random_uuid()::text; sp text := gen_random_uuid()::text; ga text := gen_random_uuid()::text;
  gb text := gen_random_uuid()::text; lst jsonb;
  ob text := gen_random_uuid()::text; spb text := gen_random_uuid()::text; sb text := gen_random_uuid()::text; nobody text := gen_random_uuid()::text;
  err text; ok text[] := '{}';
BEGIN
  ALTER TABLE public.users DROP CONSTRAINT IF EXISTS users_status_allowed;  -- 20270248: this test stores other spellings; rolled back
  INSERT INTO public.tenants (id, name, slug, plan, plan_paid_until) VALUES
    (ta, 'State test A ' || tag, 'state-test-a-' || tag, 'ENTERPRISE', now() + interval '30 days'),
    (tb, 'State test B ' || tag, 'state-test-b-' || tag, 'ENTERPRISE', now() + interval '30 days');
  INSERT INTO public.users (id, name, tenant_id, roles, status, permissions) VALUES
    (oa, 'owner a', ta, ARRAY['OWNER'], 'ACTIVE', NULL),
    (sa, 'staff a', ta, ARRAY['STAFF'], 'ACTIVE', NULL),
    (sv, 'staff off', ta, ARRAY['STAFF'], ' inactive ', NULL),
    (sp, 'manager', ta, NULL, 'ACTIVE', '{"users": {"edit": true}}'::jsonb),
    (ga, 'admin', ta, ARRAY['GLOBAL_ADMIN'], 'ACTIVE', NULL),
    (ob, 'owner b', tb, ARRAY['OWNER'], 'ACTIVE', NULL),
    (sb, 'staff b', tb, ARRAY['STAFF'], 'INACTIVE', NULL);

  -- s1
  IF pg_temp.state(oa) <> 'ACTIVE' OR pg_temp.state(sv) <> 'OFF' OR pg_temp.state(nobody) <> 'NONE' OR pg_temp.state(NULL) <> 'NONE' THEN
    RAISE EXCEPTION 'FAIL s1: % % % %', pg_temp.state(oa), pg_temp.state(sv), pg_temp.state(nobody), pg_temp.state(NULL);
  END IF;
  UPDATE public.users SET deleted_at = now() WHERE id = sv;
  IF pg_temp.state(sv) <> 'REMOVED' THEN RAISE EXCEPTION 'FAIL s1: removed+off reads %', pg_temp.state(sv); END IF;
  UPDATE public.users SET deleted_at = NULL WHERE id = sv;
  IF has_function_privilege('anon', 'public.my_login_state()', 'EXECUTE')
     OR NOT has_function_privilege('authenticated', 'public.my_login_state()', 'EXECUTE')
     OR (SELECT pronargs FROM pg_proc WHERE proname = 'my_login_state' AND pronamespace = 'public'::regnamespace) <> 0 THEN
    RAISE EXCEPTION 'FAIL s1: grants or signature';
  END IF;
  ok := ok || 's1 my_login_state: ACTIVE / OFF / REMOVED / NONE, caller only, authenticated only'::text;

  -- a1
  IF pg_temp.chk(oa, sv, 'off') <> 'ok' THEN RAISE EXCEPTION 'FAIL a1: owner off of an off login: %', pg_temp.chk(oa, sv, 'off'); END IF;
  UPDATE public.users SET status = 'ACTIVE', deleted_at = now() WHERE id = sv;
  IF pg_temp.chk(oa, sv, 'off') <> 'ok' THEN RAISE EXCEPTION 'FAIL a1: owner off of a removed login'; END IF;
  UPDATE public.users SET deleted_at = NULL WHERE id = sv;
  IF pg_temp.chk(oa, sv, 'on') <> 'ok' THEN RAISE EXCEPTION 'FAIL a1: owner on of a re-activated login'; END IF;
  UPDATE public.users SET status = 'INACTIVE' WHERE id = sv;
  IF pg_temp.chk(sp, sv, 'off') <> 'ok' THEN RAISE EXCEPTION 'FAIL a1: Users-permission login: %', pg_temp.chk(sp, sv, 'off'); END IF;
  ok := ok || 'a1 owner / Users-permission login: off for off or removed, on for active'::text;

  -- a2
  IF pg_temp.chk(oa, sa, 'off') <> 'conflict' THEN RAISE EXCEPTION 'FAIL a2: off of an active login: %', pg_temp.chk(oa, sa, 'off'); END IF;
  IF pg_temp.chk(oa, sv, 'on') <> 'conflict' THEN RAISE EXCEPTION 'FAIL a2: on of an off login'; END IF;
  IF pg_temp.chk(oa, sb, 'off') <> 'not_found' THEN RAISE EXCEPTION 'FAIL a2: other shop: %', pg_temp.chk(oa, sb, 'off'); END IF;
  IF pg_temp.chk(oa, oa, 'on') <> 'forbidden' THEN RAISE EXCEPTION 'FAIL a2: own login: %', pg_temp.chk(oa, oa, 'on'); END IF;
  IF pg_temp.chk(oa, ga, 'on') <> 'forbidden' THEN RAISE EXCEPTION 'FAIL a2: platform admin: %', pg_temp.chk(oa, ga, 'on'); END IF;
  IF pg_temp.chk(sa, sv, 'off') <> 'forbidden' THEN RAISE EXCEPTION 'FAIL a2: staff caller: %', pg_temp.chk(sa, sv, 'off'); END IF;
  IF pg_temp.chk(NULL, sv, 'off') <> 'not_signed_in' THEN RAISE EXCEPTION 'FAIL a2: no caller: %', pg_temp.chk(NULL, sv, 'off'); END IF;
  IF pg_temp.chk(oa, sv, 'maybe') <> 'conflict' THEN RAISE EXCEPTION 'FAIL a2: bad state'; END IF;
  UPDATE public.users SET status = 'INACTIVE' WHERE id = sp;
  IF pg_temp.chk(sp, sv, 'off') <> 'forbidden' THEN RAISE EXCEPTION 'FAIL a2: off caller: %', pg_temp.chk(sp, sv, 'off'); END IF;
  IF has_function_privilege('anon', 'public.login_access_check(text, text)', 'EXECUTE') THEN RAISE EXCEPTION 'FAIL a2: anon may call'; END IF;
  ok := ok || 'a2 refused: row mismatch, other shop, own login, platform admin, no Users permission, off caller, no caller'::text;

  -- a3: owner a2 is off, owner a is the only active owner -> may end a2's sessions
  INSERT INTO public.users (id, name, tenant_id, roles, status) VALUES (oa2, 'owner a2', ta, ARRAY['OWNER'], 'INACTIVE');
  IF pg_temp.chk(oa, oa2, 'off') <> 'ok' THEN RAISE EXCEPTION 'FAIL a3: off owner with another active owner: %', pg_temp.chk(oa, oa2, 'off'); END IF;
  -- shop B: its only owner switched off by the service role; a Users-permission login asks to end the owner's sessions
  INSERT INTO public.users (id, name, tenant_id, roles, status, permissions) VALUES
    (spb, 'manager b', tb, NULL, 'ACTIVE', '{"users": {"edit": true}}'::jsonb);
  PERFORM pg_temp.as_user(NULL);
  INSERT INTO public.users (id, name, tenant_id, roles, status) VALUES (gb, 'admin b', tb, ARRAY['GLOBAL_ADMIN'], 'ACTIVE');
  UPDATE public.users SET status = 'INACTIVE' WHERE id = ob;
  IF pg_temp.chk(gb, ob, 'off') <> 'conflict' THEN RAISE EXCEPTION 'FAIL a3: last owner: %', pg_temp.chk(gb, ob, 'off'); END IF;
  ok := ok || 'a3 off owner: allowed with another active owner, refused when none is left'::text;

  -- a4: a manager (Users edit, not an owner) may not touch an OWNER's login (17 Dec)
  IF pg_temp.chk(spb, ob, 'off') <> 'forbidden' THEN RAISE EXCEPTION 'FAIL a4: manager -> owner: %', pg_temp.chk(spb, ob, 'off'); END IF;
  PERFORM pg_temp.as_user(NULL);
  UPDATE public.users SET status = 'ACTIVE' WHERE id = sp;
  IF pg_temp.chk(sp, oa2, 'off') <> 'forbidden' THEN RAISE EXCEPTION 'FAIL a4: manager -> off owner: %', pg_temp.chk(sp, oa2, 'off'); END IF;
  IF pg_temp.chk(sp, sv, 'off') <> 'ok' THEN RAISE EXCEPTION 'FAIL a4: manager -> staff: %', pg_temp.chk(sp, sv, 'off'); END IF;
  ok := ok || 'a4 a manager cannot end or allow an owner''s login; staff still fine'::text;

  -- l1: login_access_list follows the same rules
  PERFORM pg_temp.as_user(oa);
  EXECUTE 'SET LOCAL ROLE authenticated';
  lst := public.login_access_list();
  EXECUTE 'RESET ROLE';
  IF (SELECT count(*) FROM jsonb_array_elements(lst) e WHERE e->>'user_id' IN (oa, ga, ob, sb)) <> 0
     OR (SELECT e->>'state' FROM jsonb_array_elements(lst) e WHERE e->>'user_id' = sv) <> 'off'
     OR (SELECT e->>'state' FROM jsonb_array_elements(lst) e WHERE e->>'user_id' = sa) <> 'on'
     OR NOT EXISTS (SELECT 1 FROM jsonb_array_elements(lst) e WHERE e->>'user_id' = oa2) THEN
    RAISE EXCEPTION 'FAIL l1: owner list %', lst;
  END IF;
  PERFORM pg_temp.as_user(sp);
  EXECUTE 'SET LOCAL ROLE authenticated';
  lst := public.login_access_list();
  EXECUTE 'RESET ROLE';
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(lst) e WHERE e->>'user_id' IN (oa, oa2, sp)) THEN
    RAISE EXCEPTION 'FAIL l1: manager list shows owners or self %', lst;
  END IF;
  IF has_function_privilege('anon', 'public.login_access_list()', 'EXECUTE') THEN RAISE EXCEPTION 'FAIL l1: anon may call'; END IF;
  ok := ok || 'l1 login_access_list: own shop only, not self / admins, owners only for an owner, states right'::text;

  RAISE EXCEPTION 'ALL OK (rolled back): %', array_to_string(ok, ' | ');
END $t$;
