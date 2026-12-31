-- ==============================================================
-- Undo 20270206_cashier_names_follow_sales_rep
-- ==============================================================
-- Puts get_cashier_names back to production's body of 15 Dec 2026 (rule 3
-- looks at bookedBy only):
--   prosrc 65fa71b6f4b392b4cf466f011d68756a -> 7eb602c30541f3bd786b84df10162560
-- Same signature, CREATE OR REPLACE: owner, grants, SECURITY DEFINER,
-- STABLE and search_path kept (checked). Writes no data.
-- Run only with the owner's yes.

DO $guard$
BEGIN
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure('public.get_cashier_names(text[])'))
     <> '65fa71b6f4b392b4cf466f011d68756a' THEN
    RAISE EXCEPTION 'get_cashier_names is not the 20270206 body; nothing changed';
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
        WHERE s."bookedBy" = u.id
          AND s.tenant_id = current_tenant_id()
      )
    );
$function$;

DO $check$
DECLARE
  v_oid oid := to_regprocedure('public.get_cashier_names(text[])');
BEGIN
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_oid) <> '7eb602c30541f3bd786b84df10162560' THEN
    RAISE EXCEPTION 'undo: body is not production''s';
  END IF;
  IF (SELECT provolatile::text || '|' || prosecdef::text || '|' || COALESCE(proconfig::text, '')
        FROM pg_proc WHERE oid = v_oid) IS DISTINCT FROM 's|true|{search_path=public}' THEN
    RAISE EXCEPTION 'undo: volatility, SECURITY DEFINER or settings changed';
  END IF;
END $check$;

NOTIFY pgrst, 'reload schema';
