-- ==============================================================
-- 20270216: legacy profiles policy on attendance; off owner and billing
-- ==============================================================
-- 1. attendance had two ALL policies. attendance_all checks
--    current_tenant_id(); the legacy tenant_isolation (role public) trusted
--    profiles.tenant_id, and profiles.user_update_own let a login with a
--    profiles row set its own tenant_id, so it could read and write another
--    shop's attendance. tenant_isolation is dropped (attendance_all stays).
--    No other policy reads profiles (checked below; the migration stops if
--    one appears). profiles: anon loses every grant; signed-in logins keep
--    SELECT and may UPDATE only name (no id, tenant_id, roles, status), and
--    lose INSERT / DELETE / TRUNCATE. No client writes profiles; one web
--    screen reads names from it (paymentActions.js); the table is empty on
--    prod. Whether to drop it is a later decision.
--    Guard: stops if either policy's text differs from what is pinned here.
-- 2. _billing_owner_tenant: an owner login that is switched off no longer
--    counts (same off rule as 20270212), so it cannot quote, change or pay
--    for a plan (get_plan_quote, set_plan_after_period, create-order,
--    verify-payment). Patched in place; marker /* off login (20270216) */.
-- 3. Left as they are, already stricter than the off rule
--    (COALESCE(status,'ACTIVE') = 'ACTIVE' exactly): _escrow_owner_tenant,
--    till_can_review, _till_user_can_sell, _till_caller_can_review_stock and
--    the dynamic-service edge function.
-- Undo: supabase/tests/profiles_attendance_billing_owner_undo.sql (exact).

SET lock_timeout = '10s';

DO $g$
DECLARE
  norm constant text := '\s+';
  r record;
BEGIN
  SELECT qual, with_check, cmd, roles::text AS roles INTO r FROM pg_policies
   WHERE schemaname = 'public' AND tablename = 'attendance' AND policyname = 'tenant_isolation';
  IF FOUND AND (r.cmd <> 'ALL' OR r.roles <> '{public}' OR r.with_check IS NOT NULL
     OR regexp_replace(r.qual, norm, ' ', 'g') <> '(tenant_id = ( SELECT profiles.tenant_id FROM profiles WHERE (profiles.id = ( SELECT auth.uid() AS uid))))') THEN
    RAISE EXCEPTION '20270216: attendance.tenant_isolation is not what was pinned (% % % %); not changed', r.cmd, r.roles, r.qual, r.with_check;
  END IF;
  SELECT qual, with_check, cmd, roles::text AS roles INTO r FROM pg_policies
   WHERE schemaname = 'public' AND tablename = 'profiles' AND policyname = 'user_update_own';
  IF FOUND AND (r.cmd <> 'UPDATE' OR r.roles <> '{authenticated}'
     OR regexp_replace(r.qual, norm, ' ', 'g') <> '(id = ( SELECT auth.uid() AS uid))'
     OR regexp_replace(coalesce(r.with_check, ''), norm, ' ', 'g') <> '(id = ( SELECT auth.uid() AS uid))') THEN
    RAISE EXCEPTION '20270216: profiles.user_update_own is not what was pinned (% % % %); not changed', r.cmd, r.roles, r.qual, r.with_check;
  END IF;
  FOR r IN SELECT schemaname, tablename, policyname FROM pg_policies
            WHERE (coalesce(qual, '') ~* '\mprofiles\M' OR coalesce(with_check, '') ~* '\mprofiles\M')
              AND NOT (schemaname = 'public' AND tablename = 'attendance' AND policyname = 'tenant_isolation') LOOP
    RAISE EXCEPTION '20270216: policy %.%.% also reads profiles; fix it the same way first', r.schemaname, r.tablename, r.policyname;
  END LOOP;
END $g$;

-- 1 ------------------------------------------------------------------------
DROP POLICY IF EXISTS tenant_isolation ON public.attendance;

REVOKE ALL ON TABLE public.profiles FROM anon;
REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON TABLE public.profiles FROM authenticated;
GRANT UPDATE (name) ON TABLE public.profiles TO authenticated;

-- 2 ------------------------------------------------------------------------
DO $b$
DECLARE r record; v_def text; v_new text; v_n int;
BEGIN
  SELECT p.oid, p.prosrc INTO r FROM pg_proc p
   WHERE p.pronamespace = 'public'::regnamespace AND p.proname = '_billing_owner_tenant'
     AND pg_get_function_identity_arguments(p.oid) = 'p_user_id uuid';
  IF NOT FOUND THEN RAISE EXCEPTION '20270216: _billing_owner_tenant(uuid) not found'; END IF;
  IF position('off login (20270216)' in r.prosrc) > 0 THEN RETURN; END IF;
  v_n := (SELECT count(*) FROM regexp_matches(r.prosrc, 'WHERE u\.id = p_user_id::text AND u\.deleted_at IS NULL', 'g'));
  IF v_n <> 1 THEN
    RAISE EXCEPTION '20270216: _billing_owner_tenant has % caller lookups, expected 1; not changed', v_n;
  END IF;
  v_new := regexp_replace(r.prosrc, '(WHERE u\.id = p_user_id::text AND u\.deleted_at IS NULL)',
    '\1 AND upper(regexp_replace(coalesce(u.status, ''''), ''\\s'', '''', ''g'')) <> ''INACTIVE'' /* off login (20270216) */');
  v_def := pg_get_functiondef(r.oid);
  IF (length(v_def) - length(replace(v_def, r.prosrc, ''))) / length(r.prosrc) <> 1 THEN
    RAISE EXCEPTION '20270216: body of _billing_owner_tenant not found exactly once in its definition';
  END IF;
  EXECUTE replace(v_def, r.prosrc, v_new);
END $b$;
