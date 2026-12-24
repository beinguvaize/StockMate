-- ==============================================================
-- UNDO of 20270208 (platform admin access only from a platform admin)
-- ==============================================================
-- NOT a test. Drops the trigger and its function and puts the three users
-- write policies back exactly as they were before 20270208. Doing this
-- reopens the hole 20270208 closed: an owner can give a row GLOBAL_ADMIN.

BEGIN;

DROP TRIGGER IF EXISTS trg_users_platform_admin_guard ON public.users;
DROP FUNCTION IF EXISTS public._users_platform_admin_guard();

ALTER POLICY tenant_insert ON public.users
  WITH CHECK (
        (tenant_id = (SELECT public.current_tenant_id()))
    AND (SELECT public.can_manage_users())
    AND ((SELECT public.is_tenant_admin()) OR NOT (COALESCE(roles, '{}'::text[]) && ARRAY['OWNER', 'GLOBAL_ADMIN']::text[])));

ALTER POLICY tenant_update ON public.users
  USING (
        (tenant_id = (SELECT public.current_tenant_id()))
    AND (SELECT public.can_manage_users())
    AND ((SELECT public.is_tenant_admin()) OR NOT (COALESCE(roles, '{}'::text[]) && ARRAY['OWNER', 'GLOBAL_ADMIN']::text[])))
  WITH CHECK (
        (tenant_id = (SELECT public.current_tenant_id()))
    AND (SELECT public.can_manage_users())
    AND ((SELECT public.is_tenant_admin()) OR NOT (COALESCE(roles, '{}'::text[]) && ARRAY['OWNER', 'GLOBAL_ADMIN']::text[])));

ALTER POLICY tenant_delete ON public.users
  USING (
        (tenant_id = (SELECT public.current_tenant_id()))
    AND (SELECT public.can_manage_users())
    AND ((SELECT public.is_tenant_admin()) OR NOT (COALESCE(roles, '{}'::text[]) && ARRAY['OWNER', 'GLOBAL_ADMIN']::text[])));

DO $check$
DECLARE
  v_old constant text := '((tenant_id = ( SELECT current_tenant_id() AS current_tenant_id)) AND ( SELECT can_manage_users() AS can_manage_users) AND (( SELECT is_tenant_admin() AS is_tenant_admin) OR (NOT (COALESCE(roles, ''{}''::text[]) && ARRAY[''OWNER''::text, ''GLOBAL_ADMIN''::text]))))';
BEGIN
  IF EXISTS (
    SELECT 1 FROM pg_policy p,
           LATERAL (VALUES (pg_get_expr(p.polqual, p.polrelid)), (pg_get_expr(p.polwithcheck, p.polrelid))) AS x(e)
     WHERE p.polrelid = 'public.users'::regclass
       AND p.polname IN ('tenant_insert', 'tenant_update', 'tenant_delete')
       AND x.e IS NOT NULL AND x.e <> v_old) THEN
    RAISE EXCEPTION 'a users policy did not come back to its pre-20270208 text';
  END IF;
END
$check$;

COMMIT;
