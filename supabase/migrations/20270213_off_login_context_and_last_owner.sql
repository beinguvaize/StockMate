-- ==============================================================
-- 20270213: an off login gets no shop context; a shop keeps one active owner
-- ==============================================================
-- Follows 20270212 (same off rule: users.deleted_at set, or users.status
-- INACTIVE trimmed in any case).
--
-- 1. get_my_tenant_context(): the phone's sign-in read. It looked the caller
--    up by id only and returned the users and tenants rows to an off login,
--    so the phone opened a shop whose every read was empty. Its one caller
--    lookup now carries the off rule, so an off login gets NULL (the phone
--    shows its no-business screen). Patched in place from the LIVE body, so
--    volatility, SECURITY DEFINER, search_path, owner and grants stay as
--    they are; where the function does not exist the step is skipped with a
--    NOTICE.
--
-- 2. trg_users_last_owner_guard: refuses switching off (status to INACTIVE),
--    soft-deleting, deleting, taking OWNER out of the roles of, or moving to
--    another shop (tenant_id) the last active OWNER login of a shop
--    (USERS_LAST_OWNER, SQLSTATE 23514). "Owner" is roles containing OWNER
--    (tenants.owner_id is not reliable). Stands aside for: restore
--    (app.restoring = on), no signed-in user (service role, cron, SQL,
--    edge functions on the service key), a platform admin, and a shop that
--    is going away (tenant row missing or tenants.deleted_at set). The
--    tenant row is locked for the check so two owners cannot switch each
--    other off at the same moment.
--    Status is compared after removing whitespace (\s); zero-width
--    characters are not stripped. Left as is: the apps only ever write
--    'ACTIVE' or 'INACTIVE'.
--    Sorts before trg_users_platform_admin_guard, trg_zy_plan_lock and
--    trg_zz_plan_user_cap (BEFORE triggers fire by name).
--
-- Undo: supabase/tests/off_login_context_and_last_owner_undo.sql (exact).

SET lock_timeout = '10s';

-- 1 ------------------------------------------------------------------------
DO $ctx$
DECLARE
  r     record;
  v_def text;
  v_new text;
  v_n   int;
BEGIN
  SELECT p.oid, p.prosrc INTO r FROM pg_proc p
   WHERE p.pronamespace = 'public'::regnamespace AND p.proname = 'get_my_tenant_context'
     AND pg_get_function_identity_arguments(p.oid) = '';
  IF NOT FOUND THEN
    RAISE NOTICE 'off login: get_my_tenant_context() not present here; skipped';
    RETURN;
  END IF;
  IF position('off login (20270213)' in r.prosrc) > 0 THEN
    RETURN;  -- already patched
  END IF;
  v_n := (SELECT count(*) FROM regexp_matches(r.prosrc, 'where u\.id = v_uid', 'gi'));
  IF v_n <> 1 THEN
    RAISE EXCEPTION 'off login: get_my_tenant_context has % caller lookups, expected 1; not changed', v_n;
  END IF;
  v_new := regexp_replace(r.prosrc, '(where u\.id = v_uid)',
    '\1 and u.deleted_at is null and upper(regexp_replace(coalesce(u.status, ''''), ''\\s'', '''', ''g'')) <> ''INACTIVE'' /* off login (20270213) */', 'i');
  v_def := pg_get_functiondef(r.oid);
  IF (length(v_def) - length(replace(v_def, r.prosrc, ''))) / length(r.prosrc) <> 1 THEN
    RAISE EXCEPTION 'off login: body of get_my_tenant_context not found exactly once in its definition';
  END IF;
  EXECUTE replace(v_def, r.prosrc, v_new);
END $ctx$;

-- 2 ------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public._users_last_owner_guard()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $g$
DECLARE
  v_off_rule constant text := 'INACTIVE';
BEGIN
  -- restore writes the shop back exactly as it was
  IF current_setting('app.restoring', true) = 'on' THEN RETURN COALESCE(NEW, OLD); END IF;
  -- no signed-in user: service role, cron, SQL, edge functions on the service key
  IF auth.uid() IS NULL THEN RETURN COALESCE(NEW, OLD); END IF;
  IF public.is_global_admin() THEN RETURN COALESCE(NEW, OLD); END IF;

  -- only an active owner going off matters
  IF NOT COALESCE(OLD.roles @> ARRAY['OWNER']::text[], false)
     OR OLD.deleted_at IS NOT NULL
     OR upper(regexp_replace(coalesce(OLD.status, ''), '\s', '', 'g')) = v_off_rule THEN
    RETURN COALESCE(NEW, OLD);
  END IF;
  -- still an active OWNER of the same shop: nothing is lost
  IF TG_OP = 'UPDATE' AND NEW.deleted_at IS NULL
     AND upper(regexp_replace(coalesce(NEW.status, ''), '\s', '', 'g')) <> v_off_rule
     AND COALESCE(NEW.roles @> ARRAY['OWNER']::text[], false)
     AND NEW.tenant_id IS NOT DISTINCT FROM OLD.tenant_id THEN
    RETURN NEW;
  END IF;

  -- the shop itself is going away. FOR NO KEY UPDATE, not FOR UPDATE: it
  -- still serialises two owners switching each other off, but does not block
  -- the FOR KEY SHARE every insert into a table referencing tenants takes.
  PERFORM 1 FROM public.tenants t WHERE t.id = OLD.tenant_id AND t.deleted_at IS NULL FOR NO KEY UPDATE;
  IF NOT FOUND THEN RETURN COALESCE(NEW, OLD); END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.users u
     WHERE u.tenant_id = OLD.tenant_id AND u.id <> OLD.id
       AND u.roles @> ARRAY['OWNER']::text[] AND u.deleted_at IS NULL
       AND upper(regexp_replace(coalesce(u.status, ''), '\s', '', 'g')) <> v_off_rule) THEN
    RAISE EXCEPTION 'USERS_LAST_OWNER: A shop must keep one active owner. Make another login an owner first.'
      USING ERRCODE = '23514';
  END IF;
  RETURN COALESCE(NEW, OLD);
END $g$;

REVOKE ALL ON FUNCTION public._users_last_owner_guard() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_users_last_owner_guard ON public.users;
CREATE TRIGGER trg_users_last_owner_guard
  BEFORE UPDATE OF status, deleted_at, roles, tenant_id OR DELETE ON public.users
  FOR EACH ROW EXECUTE FUNCTION public._users_last_owner_guard();
