-- ==============================================================
-- 20270238 client_payment_edit_permission (PRIVATE: not on main)
-- ==============================================================
-- delete_client_payment, edit_client_payment and the UPDATE policy on
-- client_payments checked the shop only. The web shows Edit / Delete payment
-- only to a login with Clients 'edit'; the server now asks the same rule,
-- caller_may('clients', 'edit') (20270133), in all three places:
--   * the two functions, right after the shop check: 'Access denied',
--     hint NO_PERMISSION (anchor swap on lines present since 20270141);
--   * policy tenant_update: shop match AND caller_may, or a global admin as
--     before; USING and WITH CHECK; for authenticated only (anon has no
--     EXECUTE on caller_may and never matched a row). Both calls sit in a
--     sub-select so the planner runs them once per statement, not per row.
-- INSERT is left as it is: the phone's Record payment inserts directly.
-- The definer functions that write payments (sales, settlements, the replay)
-- bypass row security and are not affected.
-- Undo: supabase/tests/client_payment_edit_permission_undo.sql

DO $mig$
DECLARE v_def text;
BEGIN
  PERFORM set_config('lock_timeout', '10s', true);
  IF (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace
       AND proname IN ('delete_client_payment', 'edit_client_payment') AND prosrc LIKE '%20270238%') <> 0 THEN
    RAISE EXCEPTION '20270238: already applied';
  END IF;
  -- The undo puts this exact policy back, so refuse any other starting point.
  IF NOT EXISTS (SELECT 1 FROM pg_policies WHERE schemaname = 'public' AND tablename = 'client_payments'
                   AND policyname = 'tenant_update' AND cmd = 'UPDATE' AND permissive = 'PERMISSIVE'
                   AND roles = '{public}'::name[] AND with_check IS NULL
                   AND qual = '((tenant_id = ( SELECT current_tenant_id() AS current_tenant_id)) OR ( SELECT is_global_admin() AS is_global_admin))')
     OR (SELECT count(*) FROM pg_policies WHERE schemaname = 'public' AND tablename = 'client_payments'
           AND cmd IN ('UPDATE', 'ALL')) <> 1 THEN
    RAISE EXCEPTION '20270238: the client_payments UPDATE policy is not the expected one';
  END IF;

  EXECUTE $ddl$
    CREATE FUNCTION pg_temp.sw_20270238(p_src text, p_from text, p_to text, p_what text)
    RETURNS text LANGUAGE plpgsql AS $f$
    DECLARE v_n int := (length(p_src) - length(replace(p_src, p_from, ''))) / length(p_from);
    BEGIN
      IF v_n <> 1 THEN
        RAISE EXCEPTION '%: anchor "%" found % times', '20270238', p_what, v_n;
      END IF;
      RETURN replace(p_src, p_from, p_to);
    END $f$
  $ddl$;

  v_def := pg_temp.sw_20270238(pg_get_functiondef('public.delete_client_payment(uuid,text)'::regprocedure),
    E'  IF NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin() THEN\n    RAISE EXCEPTION ''Access denied'';\n  END IF;\n',
    E'  IF NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin() THEN\n    RAISE EXCEPTION ''Access denied'';\n  END IF;\n  -- client_payment_edit_permission (20270238): the shop''s own login must\n  -- also be allowed to edit clients (the web''s Clients ''edit'' gate).\n  IF NOT public.caller_may(''clients'', ''edit'') THEN\n    RAISE EXCEPTION USING MESSAGE = ''Access denied'', HINT = ''NO_PERMISSION'';\n  END IF;\n',
    'delete_client_payment');
  EXECUTE v_def;

  v_def := pg_temp.sw_20270238(pg_get_functiondef('public.edit_client_payment(uuid,text,numeric,text,date,text)'::regprocedure),
    E'  IF NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin() THEN\n    RAISE EXCEPTION ''Access denied'';\n  END IF;\n',
    E'  IF NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin() THEN\n    RAISE EXCEPTION ''Access denied'';\n  END IF;\n  -- client_payment_edit_permission (20270238): the shop''s own login must\n  -- also be allowed to edit clients (the web''s Clients ''edit'' gate).\n  IF NOT public.caller_may(''clients'', ''edit'') THEN\n    RAISE EXCEPTION USING MESSAGE = ''Access denied'', HINT = ''NO_PERMISSION'';\n  END IF;\n',
    'edit_client_payment');
  EXECUTE v_def;

  DROP FUNCTION pg_temp.sw_20270238(text, text, text, text);

  ALTER POLICY tenant_update ON public.client_payments TO authenticated
    USING (
           ((tenant_id = (SELECT public.current_tenant_id())) AND (SELECT public.caller_may('clients', 'edit')))
           OR (SELECT public.is_global_admin()))
    WITH CHECK (
           ((tenant_id = (SELECT public.current_tenant_id())) AND (SELECT public.caller_may('clients', 'edit')))
           OR (SELECT public.is_global_admin()));

  IF (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace
       AND proname IN ('delete_client_payment', 'edit_client_payment') AND prosrc LIKE '%20270238%') <> 2 THEN
    RAISE EXCEPTION '20270238: self-check failed';
  END IF;
  NOTIFY pgrst, 'reload schema';
END
$mig$;
