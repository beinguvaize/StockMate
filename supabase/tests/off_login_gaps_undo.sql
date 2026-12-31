-- Undo for 20270248_off_login_gaps.sql (exact: the bodies come back byte for byte).
SET lock_timeout = '10s';
DO $undo$
DECLARE
  v_old constant text := E'  SELECT tenant_id INTO v_tenant_id FROM public.users WHERE id = p_user_id::text LIMIT 1;\n';
  v_new constant text :=
       E'  -- Own shop through the helper: NULL when the login is off or removed. /* off login (20270248) */\n'
    || E'  IF p_user_id IS NOT DISTINCT FROM auth.uid() THEN v_tenant_id := public.current_tenant_id();\n'
    || E'  ELSE SELECT tenant_id INTO v_tenant_id FROM public.users WHERE id = p_user_id::text LIMIT 1; END IF;\n';
  r record;
BEGIN
  FOR r IN SELECT p.oid, p.proname, p.prosrc FROM pg_proc p
            WHERE p.pronamespace = 'public'::regnamespace
              AND p.proname IN ('convert_sale_to_invoice', 'enqueue_irn_request')
              AND position('off login (20270248)' in p.prosrc) > 0
  LOOP
    IF position(v_new in r.prosrc) = 0 THEN RAISE EXCEPTION 'undo: % was changed after 20270248; not restored', r.proname; END IF;
    EXECUTE replace(pg_get_functiondef(r.oid), r.prosrc, replace(r.prosrc, v_new, v_old));
  END LOOP;
  ALTER TABLE public.users DROP CONSTRAINT IF EXISTS users_status_allowed;
END $undo$;
