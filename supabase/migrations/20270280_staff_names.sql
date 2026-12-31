-- ============================================================================
-- staff_names: a shop's staff by name, for the screens that only pick a person
-- ============================================================================
--
-- The driver on a trip, the person on an appointment, the name beside a route: these need a name and
-- a position. They read this view from now on, and so does the phone's own copy. The payroll and staff
-- screens go on reading the staff record.
--
-- One row per staff record of the caller's shop (a global admin sees every shop, as elsewhere):
--   id, tenant_id, name, position, status
--   user_id      the login linked to the person: a driver's phone finds its own route by it
--   updated_at, deleted_at    the phone asks for what changed since, removals included
--
-- Read only: SELECT to signed-in users and nothing else. The view asks for the shop itself.
-- No table, function, trigger or row changes. Run twice, the second run changes nothing.
--
-- Goes in BEFORE the web and the phone that read it.
-- Undo: DROP VIEW public.staff_names;  (only after web and phone no longer read it)
-- Test: supabase/tests/staff_names_local.sh
-- ============================================================================

SET LOCAL lock_timeout = '10s';

CREATE OR REPLACE VIEW public.staff_names WITH (security_barrier = true, security_invoker = false) AS
  SELECT e.id, e.tenant_id, e.name, e.position, e.status, e.user_id, e.updated_at, e.deleted_at
    FROM public.employees e
   WHERE e.tenant_id = (SELECT public.current_tenant_id()) OR (SELECT public.is_global_admin());

COMMENT ON VIEW public.staff_names IS 'A shop''s staff by name (20270280). Read by staff pickers and the phone''s copy.';

REVOKE ALL ON public.staff_names FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.staff_names TO authenticated, service_role;

DO $check$
BEGIN
  IF (SELECT string_agg(column_name::text, ',' ORDER BY ordinal_position) FROM information_schema.columns
       WHERE table_schema = 'public' AND table_name = 'staff_names')
     IS DISTINCT FROM 'id,tenant_id,name,position,status,user_id,updated_at,deleted_at' THEN
    RAISE EXCEPTION 'staff_names does not have the columns it should; nothing changed';
  END IF;
  IF has_table_privilege('anon', 'public.staff_names', 'SELECT')
     OR has_table_privilege('authenticated', 'public.staff_names', 'INSERT, UPDATE, DELETE, TRUNCATE')
     OR NOT has_table_privilege('authenticated', 'public.staff_names', 'SELECT') THEN
    RAISE EXCEPTION 'staff_names is not read only for signed-in users; nothing changed';
  END IF;
END
$check$;

NOTIFY pgrst, 'reload schema';
