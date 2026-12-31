-- ==============================================================
-- 20270214: my_login_state() - is MY login on, off or removed?
-- ==============================================================
-- Since 20270212 a switched-off or removed login cannot read its own users
-- row, so the apps could not tell "switched off" from "never set up" and
-- showed "This account is not set up yet". This answers that one question
-- for the caller only: ACTIVE | OFF | REMOVED | NONE (no row, or not signed
-- in). It takes no argument and returns nothing about any other login.
-- Off rule as 20270212. REMOVED wins over OFF.
-- Undo: DROP FUNCTION public.my_login_state();

SET lock_timeout = '10s';

CREATE OR REPLACE FUNCTION public.my_login_state()
RETURNS text
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $f$
  SELECT CASE
    WHEN auth.uid() IS NULL THEN 'NONE'
    ELSE COALESCE((
      SELECT CASE
        WHEN u.deleted_at IS NOT NULL THEN 'REMOVED'
        WHEN upper(regexp_replace(coalesce(u.status, ''), '\s', '', 'g')) = 'INACTIVE' THEN 'OFF'
        ELSE 'ACTIVE'
      END
        FROM public.users u
       WHERE u.id = (auth.uid())::text
       LIMIT 1), 'NONE')
  END;
$f$;

REVOKE ALL ON FUNCTION public.my_login_state() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.my_login_state() TO authenticated;
