-- UNDO 20270238 (exact reverse: both bodies lose the check, the UPDATE policy
-- is the shop-only one again)
DO $undo$
DECLARE v_def text;
BEGIN
  PERFORM set_config('lock_timeout', '10s', true);
  IF (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace
       AND proname IN ('delete_client_payment', 'edit_client_payment') AND prosrc LIKE '%20270238%') <> 2 THEN
    RAISE EXCEPTION '20270238 is not applied';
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

  v_def := pg_temp.sw_20270238(pg_get_functiondef('public.edit_client_payment(uuid,text,numeric,text,date,text)'::regprocedure),
    E'  IF NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin() THEN\n    RAISE EXCEPTION ''Access denied'';\n  END IF;\n  -- client_payment_edit_permission (20270238): the shop''s own login must\n  -- also be allowed to edit clients (the web''s Clients ''edit'' gate).\n  IF NOT public.caller_may(''clients'', ''edit'') THEN\n    RAISE EXCEPTION USING MESSAGE = ''Access denied'', HINT = ''NO_PERMISSION'';\n  END IF;\n',
    E'  IF NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin() THEN\n    RAISE EXCEPTION ''Access denied'';\n  END IF;\n',
    'edit_client_payment');
  EXECUTE v_def;

  v_def := pg_temp.sw_20270238(pg_get_functiondef('public.delete_client_payment(uuid,text)'::regprocedure),
    E'  IF NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin() THEN\n    RAISE EXCEPTION ''Access denied'';\n  END IF;\n  -- client_payment_edit_permission (20270238): the shop''s own login must\n  -- also be allowed to edit clients (the web''s Clients ''edit'' gate).\n  IF NOT public.caller_may(''clients'', ''edit'') THEN\n    RAISE EXCEPTION USING MESSAGE = ''Access denied'', HINT = ''NO_PERMISSION'';\n  END IF;\n',
    E'  IF NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin() THEN\n    RAISE EXCEPTION ''Access denied'';\n  END IF;\n',
    'delete_client_payment');
  EXECUTE v_def;

  DROP FUNCTION pg_temp.sw_20270238(text, text, text, text);

  -- ALTER POLICY cannot take a WITH CHECK away, so the policy is recreated.
  DROP POLICY tenant_update ON public.client_payments;
  CREATE POLICY tenant_update ON public.client_payments FOR UPDATE
    USING ((tenant_id = (SELECT public.current_tenant_id())) OR (SELECT public.is_global_admin()));
  NOTIFY pgrst, 'reload schema';
END
$undo$;
