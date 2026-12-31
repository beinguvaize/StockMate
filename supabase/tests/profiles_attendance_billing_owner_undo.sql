-- Undo for 20270216_profiles_attendance_and_billing_owner.sql (exact).
SET lock_timeout = '10s';
DROP POLICY IF EXISTS tenant_isolation ON public.attendance;
CREATE POLICY tenant_isolation ON public.attendance AS PERMISSIVE FOR ALL TO public
  USING (tenant_id = (SELECT profiles.tenant_id FROM profiles WHERE profiles.id = (SELECT auth.uid() AS uid)));
REVOKE UPDATE (name) ON TABLE public.profiles FROM authenticated;
-- Re-granted in the original order (anon, authenticated, service_role) so
-- the table ACL is byte-for-byte what it was.
REVOKE ALL ON TABLE public.profiles FROM anon, authenticated, service_role;
GRANT ALL ON TABLE public.profiles TO anon;
GRANT ALL ON TABLE public.profiles TO authenticated;
GRANT ALL ON TABLE public.profiles TO service_role;
DO $undo$
DECLARE r record; v_new text;
BEGIN
  SELECT p.oid, p.prosrc INTO r FROM pg_proc p
   WHERE p.pronamespace = 'public'::regnamespace AND p.proname = '_billing_owner_tenant'
     AND position('off login (20270216)' in p.prosrc) > 0;
  IF NOT FOUND THEN RETURN; END IF;
  v_new := replace(r.prosrc,
    ' AND upper(regexp_replace(coalesce(u.status, ''''), ''\s'', '''', ''g'')) <> ''INACTIVE'' /* off login (20270216) */', '');
  IF position('off login (20270216)' in v_new) > 0 THEN RAISE EXCEPTION 'undo: _billing_owner_tenant not restored'; END IF;
  EXECUTE replace(pg_get_functiondef(r.oid), r.prosrc, v_new);
END $undo$;
