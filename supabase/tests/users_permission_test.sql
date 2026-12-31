-- ==============================================================
-- Logins follow the Users permission (20261128_users_follow_the_users_permission)
-- ==============================================================
-- A throwaway tenant with five logins, each acting through the REST role
-- (`authenticated`) with its own JWT:
--
--   owner         OWNER                         may insert / update / delete
--   staff         STAFF, no Users permission    refused all three
--   custom_with   CUSTOM, users.edit = true     may, on non-owner rows only
--   custom_view   CUSTOM, users.view only       refused all three
--   custom_without CUSTOM, no Users             refused all three
--
-- plus: custom_with cannot touch the owner row, cannot hand out OWNER, and a
-- second tenant's login is never reachable. Also: can_manage_users() is STABLE.
--
-- Side-effect-free: BEGIN / ROLLBACK. Over MCP, replace the final NOTICE with
-- RAISE EXCEPTION so the pass line shows and nothing can commit.

BEGIN;

DO $test$
DECLARE
  t1 uuid := gen_random_uuid();
  t2 uuid := gen_random_uuid();
  ids jsonb := jsonb_build_object(
    'owner', gen_random_uuid()::text, 'staff', gen_random_uuid()::text,
    'custom_with', gen_random_uuid()::text, 'custom_view', gen_random_uuid()::text,
    'custom_without', gen_random_uuid()::text);
  target text := gen_random_uuid()::text;
  other_tenant_user text := gen_random_uuid()::text;
  actor text;
  expect_ok boolean;
  n int;
  ok boolean;
  passed int := 0;
  newid text;
BEGIN
  IF (SELECT provolatile FROM pg_proc WHERE oid = 'public.can_manage_users()'::regprocedure) <> 's' THEN
    RAISE EXCEPTION 'FAIL: can_manage_users() must be STABLE';
  END IF;
  passed := passed + 1;

  INSERT INTO public.tenants (id, name, slug, plan) VALUES
    (t1, 'Users perm test', 'users-perm-test-' || left(t1::text, 8), 'ENTERPRISE'),  -- six logins: more than Pro allows
    (t2, 'Users perm other', 'users-perm-other-' || left(t2::text, 8), 'PRO');

  INSERT INTO public.users (id, name, email, roles, status, permissions, tenant_id) VALUES
    (ids->>'owner',          'O',  'o@perm.test',  ARRAY['OWNER'],  'ACTIVE', '{}', t1),
    (ids->>'staff',          'S',  's@perm.test',  ARRAY['STAFF'],  'ACTIVE', '{"sales":{"view":true,"edit":true}}', t1),
    (ids->>'custom_with',    'CW', 'cw@perm.test', ARRAY['CUSTOM'], 'ACTIVE', '{"users":{"view":true,"edit":true}}', t1),
    (ids->>'custom_view',    'CV', 'cv@perm.test', ARRAY['CUSTOM'], 'ACTIVE', '{"users":{"view":true,"edit":false}}', t1),
    (ids->>'custom_without', 'CN', 'cn@perm.test', ARRAY['CUSTOM'], 'ACTIVE', '{"sales":{"view":true,"edit":true}}', t1),
    (target,                 'T',  't@perm.test',  ARRAY['SALES'],  'ACTIVE', '{}', t1),
    (other_tenant_user,      'X',  'x@perm.test',  ARRAY['SALES'],  'ACTIVE', '{}', t2);

  FOREACH actor IN ARRAY ARRAY['owner','staff','custom_with','custom_view','custom_without'] LOOP
    expect_ok := actor IN ('owner', 'custom_with');
    PERFORM set_config('request.jwt.claims', format('{"sub":"%s","role":"authenticated"}', ids->>actor), true);
    EXECUTE 'SET LOCAL ROLE authenticated';

    -- UPDATE (also how the web deactivates and soft-deletes)
    UPDATE public.users SET name = 'T-' || actor WHERE id = target;
    GET DIAGNOSTICS n = ROW_COUNT;
    IF (n = 1) IS DISTINCT FROM expect_ok THEN
      RAISE EXCEPTION 'FAIL: % update other login: expected %, rows %', actor, expect_ok, n;
    END IF;
    passed := passed + 1;

    -- INSERT
    newid := gen_random_uuid()::text;
    BEGIN
      INSERT INTO public.users (id, name, email, roles, status, tenant_id)
      VALUES (newid, 'New', newid || '@perm.test', ARRAY['SALES'], 'ACTIVE', t1);
      ok := true;
    EXCEPTION WHEN insufficient_privilege THEN ok := false;
    END;
    IF ok IS DISTINCT FROM expect_ok THEN
      RAISE EXCEPTION 'FAIL: % insert login: expected %, got %', actor, expect_ok, ok;
    END IF;
    passed := passed + 1;

    -- DELETE (the row just inserted, or the target if insert was refused)
    DELETE FROM public.users WHERE id = CASE WHEN ok THEN newid ELSE target END;
    GET DIAGNOSTICS n = ROW_COUNT;
    IF (n = 1) IS DISTINCT FROM expect_ok THEN
      RAISE EXCEPTION 'FAIL: % delete login: expected %, rows %', actor, expect_ok, n;
    END IF;
    passed := passed + 1;

    -- Never another tenant's login
    UPDATE public.users SET name = 'hijack' WHERE id = other_tenant_user;
    GET DIAGNOSTICS n = ROW_COUNT;
    IF n <> 0 THEN RAISE EXCEPTION 'FAIL: % changed another tenant''s login', actor; END IF;
    passed := passed + 1;

    EXECUTE 'RESET ROLE';
  END LOOP;

  -- custom_with: not on the owner, not making an owner, not making itself owner
  PERFORM set_config('request.jwt.claims', format('{"sub":"%s","role":"authenticated"}', ids->>'custom_with'), true);
  EXECUTE 'SET LOCAL ROLE authenticated';

  UPDATE public.users SET name = 'x' WHERE id = ids->>'owner';
  GET DIAGNOSTICS n = ROW_COUNT;
  IF n <> 0 THEN RAISE EXCEPTION 'FAIL: custom_with changed the owner row'; END IF;
  DELETE FROM public.users WHERE id = ids->>'owner';
  GET DIAGNOSTICS n = ROW_COUNT;
  IF n <> 0 THEN RAISE EXCEPTION 'FAIL: custom_with removed the owner row'; END IF;
  passed := passed + 2;

  BEGIN
    UPDATE public.users SET roles = ARRAY['OWNER'] WHERE id = ids->>'custom_with';
    ok := true;
  EXCEPTION WHEN insufficient_privilege THEN ok := false;
  END;
  IF ok THEN RAISE EXCEPTION 'FAIL: custom_with made itself owner'; END IF;
  passed := passed + 1;

  BEGIN
    newid := gen_random_uuid()::text;
    INSERT INTO public.users (id, name, email, roles, status, tenant_id)
    VALUES (newid, 'Boss', newid || '@perm.test', ARRAY['OWNER'], 'ACTIVE', t1);
    ok := true;
  EXCEPTION WHEN insufficient_privilege THEN ok := false;
  END;
  IF ok THEN RAISE EXCEPTION 'FAIL: custom_with created an owner'; END IF;
  passed := passed + 1;

  EXECUTE 'RESET ROLE';

  -- A deactivated manager loses it
  UPDATE public.users SET status = 'INACTIVE' WHERE id = ids->>'custom_with';
  PERFORM set_config('request.jwt.claims', format('{"sub":"%s","role":"authenticated"}', ids->>'custom_with'), true);
  EXECUTE 'SET LOCAL ROLE authenticated';
  UPDATE public.users SET name = 'late' WHERE id = target;
  GET DIAGNOSTICS n = ROW_COUNT;
  IF n <> 0 THEN RAISE EXCEPTION 'FAIL: an inactive manager still changed a login'; END IF;
  passed := passed + 1;
  EXECUTE 'RESET ROLE';

  RAISE NOTICE 'OK: users permission -- % assertions pass', passed;
END
$test$;

ROLLBACK;
