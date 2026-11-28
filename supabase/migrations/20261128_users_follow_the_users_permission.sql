-- ==============================================================
-- Logins (public.users) follow the Users permission
-- ==============================================================
-- Before: INSERT / UPDATE / DELETE on public.users required is_tenant_admin()
-- (OWNER or GLOBAL_ADMIN). So a STAFF login calling the REST API directly was
-- already refused -- good -- but so was a Custom login the owner had given the
-- Users permission, which the web page then let in and every save failed.
--
-- After: the owner, or a login whose own users row has permissions.users.edit
-- = true (and is active, not removed), may write logins in their own tenant.
-- A login that is not the owner may not create, change or remove an owner or
-- a platform admin row, nor give anyone those roles -- otherwise the Users
-- permission would be a way to make yourself owner.
--
-- The permission is read from public.users (the row RLS already trusts),
-- never from auth user_metadata, which the user can write themselves.
--
-- SELECT is unchanged: every member reads their tenant's logins (names on
-- reports, audit log).
--
-- can_manage_users() is STABLE SECURITY DEFINER with a pinned search_path,
-- the same shape and volatility as is_tenant_admin(), so the policies can
-- wrap it in (SELECT ...) and the planner evaluates it once per statement.
-- ==============================================================

CREATE OR REPLACE FUNCTION public.can_manage_users()
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  SELECT EXISTS (
    SELECT 1 FROM public.users
     WHERE id = (auth.uid())::text
       AND (
             roles @> ARRAY['OWNER']::text[]
          OR roles @> ARRAY['GLOBAL_ADMIN']::text[]
          OR (    deleted_at IS NULL
              AND coalesce(status, 'ACTIVE') = 'ACTIVE'
              AND coalesce((permissions -> 'users' ->> 'edit')::boolean, false))
       )
  );
$function$;

REVOKE ALL ON FUNCTION public.can_manage_users() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.can_manage_users() TO authenticated, service_role;

COMMENT ON FUNCTION public.can_manage_users() IS
  'Owner, global admin, or an active login with permissions.users.edit. Read from public.users, never user_metadata.';

-- A row a non-owner manager may touch: not an owner, not a platform admin.
-- Written inline in each policy (on the row itself) rather than as a function.

DROP POLICY IF EXISTS tenant_insert ON public.users;
CREATE POLICY tenant_insert ON public.users
  FOR INSERT TO authenticated
  WITH CHECK (
    tenant_id = (SELECT public.current_tenant_id())
    AND (SELECT public.can_manage_users())
    AND (
      (SELECT public.is_tenant_admin())
      OR NOT (coalesce(roles, '{}'::text[]) && ARRAY['OWNER','GLOBAL_ADMIN']::text[])
    )
  );

DROP POLICY IF EXISTS tenant_update ON public.users;
CREATE POLICY tenant_update ON public.users
  FOR UPDATE TO authenticated
  USING (
    tenant_id = (SELECT public.current_tenant_id())
    AND (SELECT public.can_manage_users())
    AND (
      (SELECT public.is_tenant_admin())
      OR NOT (coalesce(roles, '{}'::text[]) && ARRAY['OWNER','GLOBAL_ADMIN']::text[])
    )
  )
  WITH CHECK (
    tenant_id = (SELECT public.current_tenant_id())
    AND (SELECT public.can_manage_users())
    AND (
      (SELECT public.is_tenant_admin())
      OR NOT (coalesce(roles, '{}'::text[]) && ARRAY['OWNER','GLOBAL_ADMIN']::text[])
    )
  );

DROP POLICY IF EXISTS tenant_delete ON public.users;
CREATE POLICY tenant_delete ON public.users
  FOR DELETE TO authenticated
  USING (
    tenant_id = (SELECT public.current_tenant_id())
    AND (SELECT public.can_manage_users())
    AND (
      (SELECT public.is_tenant_admin())
      OR NOT (coalesce(roles, '{}'::text[]) && ARRAY['OWNER','GLOBAL_ADMIN']::text[])
    )
  );
