-- ==============================================================
-- UNDO of 20270209 (caller check on six SECURITY DEFINER functions)
-- ==============================================================
-- NOT a test. Takes out exactly the block 20270209 put at the top of each
-- body (matched as exact text, so nothing else can be touched) and creates
-- the function again. A function without the block is left alone.
-- Also takes out the same block marked "(20270208)": the number it carried
-- when it was first tried on DEV on 17 Dec 2026.

DO $undo$
DECLARE
  r      record;
  m      text;
  v_def  text;
  v_new  text;
  v_user text;
  v_shop text;
BEGIN
  FOR r IN
    SELECT p.oid, p.proname FROM pg_proc p
     WHERE p.pronamespace = 'public'::regnamespace
       AND p.proname IN ('process_sale', 'edit_sale', 'process_purchase',
                         'create_order', 'settle_purchase_payment', 'resolve_price')
  LOOP
    v_def := pg_get_functiondef(r.oid);
    v_new := v_def;
    FOREACH m IN ARRAY ARRAY['20270209', '20270208'] LOOP
      v_user :=
           E'  -- caller check (' || m || E'): the login named in p_user_id must be a login of the caller''s own shop\n'
        || E'  IF p_user_id IS NOT NULL AND NOT public.is_global_admin()\n'
        || E'     AND NOT EXISTS (SELECT 1 FROM public.users cc_u\n'
        || E'                      WHERE cc_u.id = p_user_id::text AND cc_u.tenant_id = public.current_tenant_id()) THEN\n'
        || E'    RAISE EXCEPTION ''Access denied'';\n'
        || E'  END IF;\n';
      v_shop :=
           E'  -- caller check (' || m || E'): p_tenant_id must be the caller''s own shop\n'
        || E'  IF NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin() THEN\n'
        || E'    RAISE EXCEPTION ''Access denied'';\n'
        || E'  END IF;\n';
      v_new := replace(replace(v_new, v_user, ''), v_shop, '');
    END LOOP;
    IF v_new <> v_def THEN
      EXECUTE v_new;
      RAISE NOTICE 'undone: %', r.proname;
    END IF;
    IF (SELECT prosrc FROM pg_proc WHERE oid = r.oid) LIKE '%caller check (202702%' THEN
      RAISE EXCEPTION '%: a caller check block is still there', r.proname;
    END IF;
  END LOOP;
END
$undo$;
