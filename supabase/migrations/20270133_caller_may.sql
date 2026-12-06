-- caller_may: the app's permission rule, on the server
-- ============================================================================
--
-- Reworked 6 Dec 2026 (was 20270105_a_caller_may). New function; nothing on
-- production is replaced.
--
-- Deleting a bill or a purchase was refused or allowed only by what each app
-- drew: the Sales page offered "Hold to delete" to everyone, and any signed-in
-- user of the shop could call delete_sale directly. The delete paths
-- (delete_sale 20270134, delete_purchase 20270136) need the same rule the
-- screens use, decided where no device can skip it.
--
-- caller_may(module, action) mirrors AuthContext.hasPermission
-- (src/context/AuthContext.jsx), first match wins:
--   GLOBAL_ADMIN, OWNER            everything
--   STAFF                          view anything; anything else only on
--                                  sales, clients, daybook
--   SALES                          sales, clients, daybook
--   INVENTORY                      inventory, purchases, suppliers
--   DRIVER                         vehicles, sales
--   anyone else (CUSTOM)           users.permissions -> module -> action,
--                                  and, like can_edit_settings() /
--                                  can_manage_users(), only for an active,
--                                  not-removed login
-- Identity comes from auth.uid() and public.users only (never JWT metadata).
-- It is the general form of can_edit_settings() and can_write_daybook(); those
-- are left as they are (not touched here).
--
-- STABLE, SECURITY DEFINER (reads public.users past RLS, only the caller's
-- own row), pinned search_path. Executable by authenticated: it answers only
-- about the caller. Not by anon or PUBLIC.
--
-- Rollback: DROP FUNCTION public.caller_may(text, text);
-- (only after 20270134 and 20270136 are rolled back: they call it).

DO $guard$
BEGIN
  IF to_regprocedure('public.caller_may(text,text)') IS NOT NULL THEN
    RAISE EXCEPTION 'caller_may already exists: this migration has run, or something else defined it';
  END IF;
END
$guard$;

CREATE FUNCTION public.caller_may(p_module text, p_action text DEFAULT 'view')
RETURNS boolean
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path TO 'public'
AS $function$
-- caller_may (20270133)
  -- AuthContext.hasPermission on the server.
  SELECT COALESCE((
    SELECT CASE
      WHEN u.roles @> ARRAY['GLOBAL_ADMIN']::text[] THEN true
      WHEN u.roles @> ARRAY['OWNER']::text[]        THEN true
      WHEN u.roles @> ARRAY['STAFF']::text[]        THEN
        lower(p_action) = 'view' OR lower(p_module) IN ('sales', 'clients', 'daybook')
      WHEN u.roles @> ARRAY['SALES']::text[]        THEN lower(p_module) IN ('sales', 'clients', 'daybook')
      WHEN u.roles @> ARRAY['INVENTORY']::text[]    THEN lower(p_module) IN ('inventory', 'purchases', 'suppliers')
      WHEN u.roles @> ARRAY['DRIVER']::text[]       THEN lower(p_module) IN ('vehicles', 'sales')
      ELSE u.deleted_at IS NULL
           AND COALESCE(u.status, 'ACTIVE') = 'ACTIVE'
           -- '= true' rather than ::boolean: a malformed value is a "no".
           AND COALESCE((u.permissions -> p_module ->> p_action) = 'true', false)
    END
      FROM public.users u
     WHERE u.id = (auth.uid())::text
  ), false);
$function$;

REVOKE ALL ON FUNCTION public.caller_may(text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.caller_may(text, text) TO authenticated, service_role;

COMMENT ON FUNCTION public.caller_may(text, text) IS
  'Mirrors web hasPermission(module, action) for the caller (auth.uid()): role templates, else users.permissions for an active login.';

NOTIFY pgrst, 'reload schema';
