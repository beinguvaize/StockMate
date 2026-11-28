-- Day Book writes need the Day Book edit permission.
--
-- Read from production's catalog (pg_policies, 28 Nov 2026): every write
-- path behind the Day Book only checked the TENANT.
--   · day_book            tenant_insert / tenant_update: tenant_id = current_tenant_id()
--   · bank_transactions   tenant_isolation (ALL) + tenant_insert: tenant only
--   · account_transactions acctxn_all (ALL): tenant only
-- so a view-only login (a CUSTOM role with daybook.edit = false, or an
-- INVENTORY / DRIVER login) could save a cash count, close a day, post a
-- DAY_CLOSE_VARIANCE cash adjustment and change bank matches by calling
-- PostgREST directly, whatever the screen showed.
--
-- Fix: RESTRICTIVE policies, ANDed onto whatever permissive policies a
-- project already has. That leaves tenant isolation exactly as it is (dev
-- and prod differ there) and adds only "and you may edit the Day Book".
-- account_transactions is shared by every money flow, so only rows with
-- ref_type = 'DAY_CLOSE_VARIANCE' are gated. SECURITY DEFINER functions
-- and triggers are unaffected (they run as the table owner).
--
-- can_write_daybook() mirrors the web's hasPermission('daybook','edit')
-- (AuthContext) and the phone's feature_gate: GLOBAL_ADMIN / OWNER / STAFF /
-- SALES yes, INVENTORY / DRIVER no, anyone else by permissions.daybook.edit.
-- STABLE like the other RLS helpers, and called as (SELECT ...) so the
-- planner evaluates it once per statement.

CREATE OR REPLACE FUNCTION public.can_write_daybook()
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  SELECT COALESCE((
    SELECT CASE
      WHEN u.roles @> ARRAY['GLOBAL_ADMIN']::text[] THEN true
      WHEN u.roles @> ARRAY['OWNER']::text[]        THEN true
      WHEN u.roles @> ARRAY['STAFF']::text[]        THEN true
      WHEN u.roles @> ARRAY['SALES']::text[]        THEN true
      WHEN u.roles @> ARRAY['INVENTORY']::text[]    THEN false
      WHEN u.roles @> ARRAY['DRIVER']::text[]       THEN false
      -- '= true' rather than ::boolean so a malformed value is a "no",
      -- not an error that fails every write.
      ELSE COALESCE((u.permissions -> 'daybook' ->> 'edit') = 'true', false)
    END
      FROM public.users u
     WHERE u.id = (auth.uid())::text
  ), false);
$function$;

REVOKE ALL ON FUNCTION public.can_write_daybook() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.can_write_daybook() TO authenticated, service_role;

-- day_book ---------------------------------------------------------------
DROP POLICY IF EXISTS daybook_edit_insert ON public.day_book;
DROP POLICY IF EXISTS daybook_edit_update ON public.day_book;
DROP POLICY IF EXISTS daybook_edit_delete ON public.day_book;
CREATE POLICY daybook_edit_insert ON public.day_book AS RESTRICTIVE FOR INSERT
  WITH CHECK ((SELECT public.can_write_daybook()));
CREATE POLICY daybook_edit_update ON public.day_book AS RESTRICTIVE FOR UPDATE
  USING ((SELECT public.can_write_daybook()))
  WITH CHECK ((SELECT public.can_write_daybook()));
CREATE POLICY daybook_edit_delete ON public.day_book AS RESTRICTIVE FOR DELETE
  USING ((SELECT public.can_write_daybook()));

-- bank_transactions (written only by the Day Book's Bank Reconciliation) ---
DROP POLICY IF EXISTS daybook_edit_insert ON public.bank_transactions;
DROP POLICY IF EXISTS daybook_edit_update ON public.bank_transactions;
DROP POLICY IF EXISTS daybook_edit_delete ON public.bank_transactions;
CREATE POLICY daybook_edit_insert ON public.bank_transactions AS RESTRICTIVE FOR INSERT
  WITH CHECK ((SELECT public.can_write_daybook()));
CREATE POLICY daybook_edit_update ON public.bank_transactions AS RESTRICTIVE FOR UPDATE
  USING ((SELECT public.can_write_daybook()))
  WITH CHECK ((SELECT public.can_write_daybook()));
CREATE POLICY daybook_edit_delete ON public.bank_transactions AS RESTRICTIVE FOR DELETE
  USING ((SELECT public.can_write_daybook()));

-- account_transactions: only the day-close variance row ---------------------
DROP POLICY IF EXISTS daybook_variance_insert ON public.account_transactions;
DROP POLICY IF EXISTS daybook_variance_update ON public.account_transactions;
DROP POLICY IF EXISTS daybook_variance_delete ON public.account_transactions;
CREATE POLICY daybook_variance_insert ON public.account_transactions AS RESTRICTIVE FOR INSERT
  WITH CHECK (ref_type IS DISTINCT FROM 'DAY_CLOSE_VARIANCE' OR (SELECT public.can_write_daybook()));
CREATE POLICY daybook_variance_update ON public.account_transactions AS RESTRICTIVE FOR UPDATE
  USING (ref_type IS DISTINCT FROM 'DAY_CLOSE_VARIANCE' OR (SELECT public.can_write_daybook()))
  WITH CHECK (ref_type IS DISTINCT FROM 'DAY_CLOSE_VARIANCE' OR (SELECT public.can_write_daybook()));
CREATE POLICY daybook_variance_delete ON public.account_transactions AS RESTRICTIVE FOR DELETE
  USING (ref_type IS DISTINCT FROM 'DAY_CLOSE_VARIANCE' OR (SELECT public.can_write_daybook()));
