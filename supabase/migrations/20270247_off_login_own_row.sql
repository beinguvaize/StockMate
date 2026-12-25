-- ==============================================================
-- 20270247: a switched-off or removed login cannot read its own row
-- ==============================================================
-- users.tenant_select on production has one clause more than DEV: "or it is
-- my own row". 20270212 closes current_tenant_id() for an off login, but this
-- clause does not ask that, so such a login still read its own users row and,
-- through tenants.tenant_member_read (which looks the shop up in users), its
-- shop's tenants row with every column.
--
-- The own-row clause stays, for a login that is on: same off rule as 20270212
-- (deleted_at set, or status INACTIVE in any case or spacing). An active
-- login reads exactly what it read before.
-- No other policy is changed: tenant_member_read and the van and vehicle
-- policies that look the shop up in users follow this one;
-- tenants.owner_read_own asks current_tenant_id() and is closed by 20270212.
--
-- Where the clause does not exist (DEV) nothing changes. A policy text this
-- file does not recognise stops it. Running it twice changes nothing.
-- Apply after 20270214 (my_login_state) and the web release that asks it:
-- an older web tells a removed login "removed" by reading its own row.
-- Undo: supabase/tests/off_login_own_row_undo.sql (exact).

SET lock_timeout = '10s';

DO $m$
DECLARE
  own constant text := '(id = (( SELECT auth.uid() AS uid))::text)';
  on_rule constant text := $r$ AND (deleted_at IS NULL) AND (upper(regexp_replace(COALESCE(status, ''::text), '\s'::text, ''::text, 'g'::text)) <> 'INACTIVE'::text)$r$;
  r record;
BEGIN
  IF to_regprocedure('public.my_login_state()') IS NULL
     OR position('off login (20270212)' in (SELECT prosrc FROM pg_proc WHERE oid = 'public.current_tenant_id()'::regprocedure)) = 0 THEN
    RAISE EXCEPTION '20270247: apply 20270212 and 20270214 first; not changed';
  END IF;
  SELECT cmd, permissive, roles::text AS roles, qual INTO r FROM pg_policies
   WHERE schemaname = 'public' AND tablename = 'users' AND policyname = 'tenant_select';
  IF NOT FOUND OR r.cmd <> 'SELECT' OR r.permissive <> 'PERMISSIVE' OR r.roles <> '{authenticated}' THEN
    RAISE EXCEPTION '20270247: users.tenant_select is not the policy expected (%)', r;
  END IF;
  IF position('auth.uid()' in r.qual) = 0 THEN
    RAISE NOTICE '20270247: users.tenant_select has no own-row clause; nothing to do';
    RETURN;
  END IF;
  IF position('(' || own || on_rule || ')' in r.qual) > 0 THEN
    RAISE NOTICE '20270247: already applied';
    RETURN;
  END IF;
  IF r.qual <> '((tenant_id = ( SELECT current_tenant_id() AS current_tenant_id)) OR ( SELECT is_global_admin() AS is_global_admin) OR ' || own || ')' THEN
    RAISE EXCEPTION '20270247: users.tenant_select is not what was pinned (%); not changed', r.qual;
  END IF;
  EXECUTE 'ALTER POLICY tenant_select ON public.users USING ('
       || replace(r.qual, own, '(' || own || on_rule || ')') || ')';
  IF position('(' || own || on_rule || ')' in (SELECT qual FROM pg_policies
       WHERE schemaname = 'public' AND tablename = 'users' AND policyname = 'tenant_select')) = 0 THEN
    RAISE EXCEPTION '20270247: the policy did not take the text expected; not changed';
  END IF;
END $m$;
