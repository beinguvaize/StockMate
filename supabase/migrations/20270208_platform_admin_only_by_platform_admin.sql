-- ============================================================================
-- Platform admin access is granted only by a platform admin or the service role
-- ============================================================================
--
-- public.users.roles decides is_global_admin(), and is_global_admin() opens
-- every shop's rows. The users policies let a login with can_manage_users()
-- write any row of its own shop, and an OWNER (is_tenant_admin()) any roles
-- at all, GLOBAL_ADMIN included. So an owner could give their own row, or a
-- new row, GLOBAL_ADMIN.
--
-- Rule after this migration, for any change to public.users:
--   adding GLOBAL_ADMIN to a row (insert with it, update that adds it),
--   removing it from a row, deleting a row that has it, or changing the id of
--   any row (which re-points a row, and its roles, at another sign-in)
-- is allowed only to
--   - the service role (JWT role service_role: edge functions), or
--   - a session with no JWT at all (migrations, SQL run by the operator), or
--   - a caller who already is a global admin (is_global_admin()).
-- Everyone else gets USERS_ROLE_FORBIDDEN (42501). Every other users write
-- (owner and Users-edit logins managing staff, OWNER grants by an owner) is
-- unchanged.
--
-- Two layers, so a later policy change cannot reopen it:
--   1. trigger trg_users_platform_admin_guard, BEFORE INSERT/UPDATE/DELETE,
--      FOR EACH ROW, on public.users;
--   2. tenant_insert / tenant_update / tenant_delete also require
--      is_global_admin() for any row carrying GLOBAL_ADMIN (old or new), so a
--      shop login cannot even touch the platform admin's row.
--
-- Restore. The trigger does NOT stand aside for app.restoring: users (with
-- profiles and user_roles) is in shop_backup_excluded() and _restore_from
-- never writes it, so a restore never needs to; a setting any session can set
-- would also be a way round the guard.
--
-- Callers that write roles, checked:
--   - create-tenant (service role): roles OWNER, STAFF -> allowed (service role).
--   - dynamic-service (service role, main and feat/growth-limits): refuses
--     GLOBAL_ADMIN itself unless the caller is one; its write is service role.
--   - create_staff_account (SECURITY DEFINER, not executable by authenticated):
--     judged by the JWT of whoever runs it, so only service role / operator.
--   - web usePeople (RLS, signed in): owners edit STAFF / CUSTOM / OWNER; an
--     unchanged GLOBAL_ADMIN on a row passes the trigger (nothing added or
--     removed) but the policy now keeps shop logins off such a row.
--   - web AuthContext bootstrap upsert of a GLOBAL_ADMIN row with no
--     tenant_id: already refused by tenant_insert today (tenant_id is NULL);
--     now also by the trigger. A platform admin is made with the service role
--     or SQL.
--
-- Undo: supabase/tests/platform_admin_only_by_platform_admin_undo.sql
-- Test: supabase/tests/platform_admin_only_by_platform_admin_test.sql
-- ============================================================================

BEGIN;

SET LOCAL lock_timeout = '10s';

-- The policies must be the ones this was written against (or already new).
DO $guard$
DECLARE
  v_old constant text := '((tenant_id = ( SELECT current_tenant_id() AS current_tenant_id)) AND ( SELECT can_manage_users() AS can_manage_users) AND (( SELECT is_tenant_admin() AS is_tenant_admin) OR (NOT (COALESCE(roles, ''{}''::text[]) && ARRAY[''OWNER''::text, ''GLOBAL_ADMIN''::text]))))';
  r record;
BEGIN
  FOR r IN
    SELECT polname, x.e
      FROM pg_policy p,
           LATERAL (VALUES (pg_get_expr(p.polqual, p.polrelid)), (pg_get_expr(p.polwithcheck, p.polrelid))) AS x(e)
     WHERE p.polrelid = 'public.users'::regclass
       AND p.polname IN ('tenant_insert', 'tenant_update', 'tenant_delete')
       AND x.e IS NOT NULL
  LOOP
    IF r.e <> v_old AND r.e NOT LIKE '%is_global_admin()%' THEN
      RAISE EXCEPTION 'users policy % is not the one this was written against (%); nothing changed', r.polname, r.e;
    END IF;
  END LOOP;
  IF (SELECT count(*) FROM pg_policy WHERE polrelid = 'public.users'::regclass
        AND polname IN ('tenant_insert', 'tenant_update', 'tenant_delete')) <> 3 THEN
    RAISE EXCEPTION 'users does not have the three tenant_* write policies; nothing changed';
  END IF;
END
$guard$;

CREATE OR REPLACE FUNCTION public._users_platform_admin_guard()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_role   text := COALESCE(auth.role(), '');
  v_old_ga boolean := false;
  v_new_ga boolean := false;
BEGIN
  -- Service role, an operator session with no JWT, or a platform admin.
  IF v_role = 'service_role'
     OR (auth.uid() IS NULL AND v_role NOT IN ('anon', 'authenticated'))
     OR public.is_global_admin() THEN
    RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
  END IF;

  IF TG_OP IN ('UPDATE', 'DELETE') THEN
    v_old_ga := COALESCE(OLD.roles, '{}'::text[]) @> ARRAY['GLOBAL_ADMIN']::text[];
  END IF;
  IF TG_OP IN ('INSERT', 'UPDATE') THEN
    v_new_ga := COALESCE(NEW.roles, '{}'::text[]) @> ARRAY['GLOBAL_ADMIN']::text[];
  END IF;

  IF v_new_ga AND NOT v_old_ga THEN
    RAISE EXCEPTION 'USERS_ROLE_FORBIDDEN: only a platform admin can give platform admin access'
      USING ERRCODE = '42501';
  END IF;
  IF v_old_ga AND NOT v_new_ga THEN
    RAISE EXCEPTION 'USERS_ROLE_FORBIDDEN: only a platform admin can remove platform admin access'
      USING ERRCODE = '42501';
  END IF;
  IF TG_OP = 'UPDATE' AND NEW.id IS DISTINCT FROM OLD.id THEN
    RAISE EXCEPTION 'USERS_ROLE_FORBIDDEN: a login''s id cannot be changed'
      USING ERRCODE = '42501';
  END IF;

  RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
END
$function$;

REVOKE ALL ON FUNCTION public._users_platform_admin_guard() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_users_platform_admin_guard ON public.users;
CREATE TRIGGER trg_users_platform_admin_guard
  BEFORE INSERT OR UPDATE OR DELETE ON public.users
  FOR EACH ROW EXECUTE FUNCTION public._users_platform_admin_guard();

-- Policies: unchanged, plus "a row carrying GLOBAL_ADMIN only for a platform admin".
ALTER POLICY tenant_insert ON public.users
  WITH CHECK (
        (tenant_id = (SELECT public.current_tenant_id()))
    AND (SELECT public.can_manage_users())
    AND ((SELECT public.is_tenant_admin()) OR NOT (COALESCE(roles, '{}'::text[]) && ARRAY['OWNER', 'GLOBAL_ADMIN']::text[]))
    AND ((SELECT public.is_global_admin()) OR NOT (COALESCE(roles, '{}'::text[]) && ARRAY['GLOBAL_ADMIN']::text[])));

ALTER POLICY tenant_update ON public.users
  USING (
        (tenant_id = (SELECT public.current_tenant_id()))
    AND (SELECT public.can_manage_users())
    AND ((SELECT public.is_tenant_admin()) OR NOT (COALESCE(roles, '{}'::text[]) && ARRAY['OWNER', 'GLOBAL_ADMIN']::text[]))
    AND ((SELECT public.is_global_admin()) OR NOT (COALESCE(roles, '{}'::text[]) && ARRAY['GLOBAL_ADMIN']::text[])))
  WITH CHECK (
        (tenant_id = (SELECT public.current_tenant_id()))
    AND (SELECT public.can_manage_users())
    AND ((SELECT public.is_tenant_admin()) OR NOT (COALESCE(roles, '{}'::text[]) && ARRAY['OWNER', 'GLOBAL_ADMIN']::text[]))
    AND ((SELECT public.is_global_admin()) OR NOT (COALESCE(roles, '{}'::text[]) && ARRAY['GLOBAL_ADMIN']::text[])));

ALTER POLICY tenant_delete ON public.users
  USING (
        (tenant_id = (SELECT public.current_tenant_id()))
    AND (SELECT public.can_manage_users())
    AND ((SELECT public.is_tenant_admin()) OR NOT (COALESCE(roles, '{}'::text[]) && ARRAY['OWNER', 'GLOBAL_ADMIN']::text[]))
    AND ((SELECT public.is_global_admin()) OR NOT (COALESCE(roles, '{}'::text[]) && ARRAY['GLOBAL_ADMIN']::text[])));

DO $check$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgrelid = 'public.users'::regclass
                   AND tgname = 'trg_users_platform_admin_guard' AND tgenabled = 'O') THEN
    RAISE EXCEPTION 'trigger missing or disabled';
  END IF;
  IF (SELECT count(*) FROM pg_policy WHERE polrelid = 'public.users'::regclass
        AND polname IN ('tenant_insert', 'tenant_update', 'tenant_delete')
        AND COALESCE(pg_get_expr(polwithcheck, polrelid), pg_get_expr(polqual, polrelid)) LIKE '%is_global_admin()%') <> 3 THEN
    RAISE EXCEPTION 'a users write policy lacks the platform admin condition';
  END IF;
  IF has_function_privilege('authenticated', 'public._users_platform_admin_guard()', 'EXECUTE')
     OR has_function_privilege('anon', 'public._users_platform_admin_guard()', 'EXECUTE') THEN
    RAISE EXCEPTION 'guard function executable by clients';
  END IF;
END
$check$;

COMMIT;
