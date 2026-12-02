-- caller_may: the app's permission rule, on the server
-- ============================================================================
--
-- Deleting a bill or a purchase was refused or allowed only by what each app
-- drew: the Sales page offered "Hold to delete" to everyone, and any signed-in
-- user of the shop could call delete_sale directly. The new delete paths
-- (delete_sale, delete_purchase) need the same rule the screens use, decided
-- where no device can skip it.
--
-- caller_may(module, action) mirrors AuthContext.hasPermission exactly:
--   GLOBAL_ADMIN, OWNER            everything
--   STAFF                          view anything; anything else only on
--                                  sales, clients, daybook
--   SALES                          sales, clients, daybook
--   INVENTORY                      inventory, purchases, suppliers
--   DRIVER                         vehicles, sales
--   anyone else (CUSTOM)           users.permissions -> module -> action
-- Identity comes from auth.uid() and public.users only (never JWT metadata).
--
-- STABLE, SECURITY DEFINER (reads public.users past RLS, only the caller's
-- own row). Executable by authenticated: it answers only about the caller.
--
-- Rollback: DROP FUNCTION public.caller_may(text, text);
-- (only after 20270105_b and 20270105_d are rolled back: they call it).

CREATE OR REPLACE FUNCTION public.caller_may(p_module text, p_action text DEFAULT 'view')
RETURNS boolean
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path TO 'public'
AS $function$
  -- caller_may (20270105_a): AuthContext.hasPermission on the server.
  SELECT COALESCE((
    SELECT CASE
      WHEN u.roles @> ARRAY['GLOBAL_ADMIN']::text[] THEN true
      WHEN u.roles @> ARRAY['OWNER']::text[]        THEN true
      WHEN u.roles @> ARRAY['STAFF']::text[]        THEN
        lower(p_action) = 'view' OR lower(p_module) IN ('sales', 'clients', 'daybook')
      WHEN u.roles @> ARRAY['SALES']::text[]        THEN lower(p_module) IN ('sales', 'clients', 'daybook')
      WHEN u.roles @> ARRAY['INVENTORY']::text[]    THEN lower(p_module) IN ('inventory', 'purchases', 'suppliers')
      WHEN u.roles @> ARRAY['DRIVER']::text[]       THEN lower(p_module) IN ('vehicles', 'sales')
      ELSE COALESCE((u.permissions -> p_module ->> p_action) = 'true', false)
    END
      FROM public.users u
     WHERE u.id = (auth.uid())::text
  ), false);
$function$;

REVOKE ALL ON FUNCTION public.caller_may(text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.caller_may(text, text) TO authenticated, service_role;
