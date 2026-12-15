-- ============================================================================
-- get_cashier_names also names the sales rep of a bill in the caller's shop
-- ============================================================================
--
-- Sales history labels a bill with cashierIdOf(sale) = bookedBy, else
-- salesRepId (src/pages/sales/lib/cashierNames.js). An id that is not in the
-- shop's staff list is asked of get_cashier_names. Its third rule only looked
-- at bookedBy, so a bill with no bookedBy whose salesRepId is an account from
-- another home shop (or a staff member since moved to another shop) came
-- back with no row, and the list showed the first six characters of the id.
--
-- Which shop is "the caller's". current_tenant_id() = the caller's
-- users.tenant_id. users.id is the primary key (one row per sign-in), there
-- is no membership table, and the web picks the shop it shows from the same
-- users.tenant_id; the only way to view another shop is a GLOBAL_ADMIN's
-- impersonation, held client-side in sessionStorage, and rule 1
-- (is_global_admin()) already covers a global admin. So rules 2 and 3 do
-- compare against the shop being viewed. (is_tenant_member() takes no
-- shop: it only says the caller has a users row, which current_tenant_id()
-- being non-NULL already implies.)
--
-- Change: rule 3 matches bookedBy OR salesRepId. Nothing is widened beyond
-- "staff of, or made a bill in, the caller's own shop": a caller still gets
-- no row for anyone else. Same signature, LANGUAGE sql, STABLE, SECURITY
-- DEFINER, search_path=public, owner, grants (authenticated, service_role;
-- not anon) - all checked after.
--
-- prosrc md5 on production: 7eb602c30541f3bd786b84df10162560 (guard)
--                   after:  65fa71b6f4b392b4cf466f011d68756a
-- Undo: supabase/tests/cashier_names_follow_sales_rep_undo.sql
-- ============================================================================

DO $guard$
DECLARE
  v_oid oid := to_regprocedure('public.get_cashier_names(text[])');
BEGIN
  IF v_oid IS NULL THEN
    RAISE EXCEPTION 'get_cashier_names(text[]) does not exist; nothing changed';
  END IF;
  IF (SELECT count(*) FROM pg_proc WHERE proname = 'get_cashier_names' AND pronamespace = 'public'::regnamespace) <> 1 THEN
    RAISE EXCEPTION 'get_cashier_names has more than one signature; nothing changed';
  END IF;
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_oid) NOT IN ('7eb602c30541f3bd786b84df10162560', '65fa71b6f4b392b4cf466f011d68756a') THEN
    RAISE EXCEPTION 'get_cashier_names differs from production''s body of 15 Dec 2026 (md5 %); nothing changed',
      (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_oid);
  END IF;
END $guard$;

CREATE OR REPLACE FUNCTION public.get_cashier_names(user_ids text[])
 RETURNS TABLE(id text, name text, email text)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  SELECT u.id, u.name, u.email
  FROM public.users u
  WHERE u.id = ANY(user_ids)
    AND (
      is_global_admin()
      OR u.tenant_id = current_tenant_id()
      OR EXISTS (
        SELECT 1 FROM public.sales s
        WHERE (s."bookedBy" = u.id OR s."salesRepId" = u.id)
          AND s.tenant_id = current_tenant_id()
      )
    );
$function$;

DO $check$
DECLARE
  v_oid oid := to_regprocedure('public.get_cashier_names(text[])');
BEGIN
  IF (SELECT count(*) FROM pg_proc WHERE proname = 'get_cashier_names' AND pronamespace = 'public'::regnamespace) <> 1 THEN
    RAISE EXCEPTION 'get_cashier_names: not exactly one signature';
  END IF;
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_oid) <> '65fa71b6f4b392b4cf466f011d68756a' THEN
    RAISE EXCEPTION 'get_cashier_names: body md5 % is not the expected one', (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_oid);
  END IF;
  IF (SELECT provolatile::text || '|' || prosecdef::text || '|' || COALESCE(proconfig::text, '') || '|'
             || pg_get_userbyid(proowner)::text || '|' || (SELECT lanname::text FROM pg_language WHERE oid = prolang)
        FROM pg_proc WHERE oid = v_oid) IS DISTINCT FROM 's|true|{search_path=public}|postgres|sql' THEN
    RAISE EXCEPTION 'get_cashier_names: volatility, SECURITY DEFINER, settings, owner or language changed';
  END IF;
  IF (SELECT array_agg(x::text ORDER BY x::text) FROM pg_proc p, unnest(p.proacl) x WHERE p.oid = v_oid)
     IS DISTINCT FROM ARRAY['authenticated=X/postgres', 'postgres=X/postgres', 'service_role=X/postgres'] THEN
    RAISE EXCEPTION 'get_cashier_names: grants changed';
  END IF;
END $check$;

NOTIFY pgrst, 'reload schema';
