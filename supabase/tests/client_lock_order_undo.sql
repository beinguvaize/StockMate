-- ==============================================================
-- UNDO 20270237 (exact reverse: the 12 bodies lose the lock lines, the
-- two helpers go)
-- ==============================================================
DO $undo$
DECLARE
  v_def text;
BEGIN
  PERFORM set_config('lock_timeout', '10s', true);
  IF to_regprocedure('public._lock_client(uuid, text)') IS NULL THEN
    RAISE EXCEPTION '20270237 is not applied';
  END IF;
  EXECUTE $ddl$
    CREATE FUNCTION pg_temp.sw_20270237(p_src text, p_from text, p_to text, p_what text)
    RETURNS text LANGUAGE plpgsql AS $f$
    DECLARE v_n int := (length(p_src) - length(replace(p_src, p_from, ''))) / length(p_from);
    BEGIN
      IF v_n <> 1 THEN
        RAISE EXCEPTION '%: anchor "%" found % times', '20270237', p_what, v_n;
      END IF;
      RETURN replace(p_src, p_from, p_to);
    END $f$
  $ddl$;

  v_def := pg_temp.sw_20270237(pg_get_functiondef('public.reverse_sales_return(text,uuid)'::regprocedure),
    E'  IF NOT FOUND THEN RAISE EXCEPTION ''Return % not found'', p_return_id; END IF;\n  -- client_lock_order (20270237): the bill''s client before the bill row, the\n  -- order edit_sale and the replay use (no lock inversion).\n  IF NOT public._lock_sale_client(v_ret.sale_id, p_tenant_id) THEN NULL; END IF;\n',
    E'  IF NOT FOUND THEN RAISE EXCEPTION ''Return % not found'', p_return_id; END IF;\n',
    'reverse_sales_return');
  EXECUTE v_def;

  v_def := pg_temp.sw_20270237(pg_get_functiondef('public.dispatch_sale(text,uuid)'::regprocedure),
    E'  -- client_lock_order (20270237): the bill''s client first, then the bill row,\n  -- the order edit_sale and the replay use (no lock inversion).\n  IF NOT public._lock_sale_client(p_sale_id, v_sale.tenant_id) THEN NULL; END IF;\n  SELECT * INTO v_sale FROM public.sales\n   WHERE id = p_sale_id AND tenant_id = v_sale.tenant_id\n   FOR UPDATE;\n',
    E'  SELECT * INTO v_sale FROM public.sales\n   WHERE id = p_sale_id AND tenant_id = v_sale.tenant_id\n   FOR UPDATE;\n',
    'dispatch_sale');
  EXECUTE v_def;

  v_def := pg_temp.sw_20270237(pg_get_functiondef('public.edit_client_payment(uuid,text,numeric,text,date,text)'::regprocedure),
    E'  -- client_lock_order (20270237): the payment''s client first, then the payment row.\n  PERFORM public._lock_client(p_tenant_id, (SELECT cp.client_id FROM public.client_payments cp\n                                              WHERE cp.id = p_payment_id AND cp.tenant_id = p_tenant_id));\n  SELECT client_id INTO v_client\n  FROM public.client_payments\n  WHERE tenant_id = p_tenant_id AND id = p_payment_id AND deleted_at IS NULL\n  FOR UPDATE;\n',
    E'  SELECT client_id INTO v_client\n  FROM public.client_payments\n  WHERE tenant_id = p_tenant_id AND id = p_payment_id AND deleted_at IS NULL\n  FOR UPDATE;\n',
    'edit_client_payment');
  EXECUTE v_def;

  v_def := pg_temp.sw_20270237(pg_get_functiondef('public.delete_client_payment(uuid,text)'::regprocedure),
    E'  -- client_lock_order (20270237): the payment''s client first, then the payment row.\n  PERFORM public._lock_client(p_tenant_id, (SELECT cp.client_id FROM public.client_payments cp\n                                              WHERE cp.id = p_payment_id AND cp.tenant_id = p_tenant_id));\n  SELECT amount, client_id INTO v_amount, v_client\n  FROM public.client_payments\n  WHERE id = p_payment_id AND tenant_id = p_tenant_id AND deleted_at IS NULL\n  FOR UPDATE;\n',
    E'  SELECT amount, client_id INTO v_amount, v_client\n  FROM public.client_payments\n  WHERE id = p_payment_id AND tenant_id = p_tenant_id AND deleted_at IS NULL\n  FOR UPDATE;\n',
    'delete_client_payment');
  EXECUTE v_def;

  v_def := pg_temp.sw_20270237(pg_get_functiondef('public.process_sales_return(text,uuid,text,text,text,text,jsonb,numeric,text,date,numeric,text)'::regprocedure),
    E'  -- client_lock_order (20270237): the bill''s client first, then the bill row,\n  -- the order edit_sale and the replay use (no lock inversion).\n  IF NOT public._lock_sale_client(p_sale_id, p_tenant_id) THEN NULL; END IF;\n  IF p_sale_id IS NOT NULL AND jsonb_typeof(p_items) = ''array'' THEN\n    SELECT CASE WHEN jsonb_typeof(s.items) = ''array'' THEN s.items END\n',
    E'  IF p_sale_id IS NOT NULL AND jsonb_typeof(p_items) = ''array'' THEN\n    SELECT CASE WHEN jsonb_typeof(s.items) = ''array'' THEN s.items END\n',
    'process_sales_return');
  EXECUTE v_def;

  v_def := pg_temp.sw_20270237(pg_get_functiondef('public.confirm_upi_sale(text)'::regprocedure),
    E'  -- client_lock_order (20270237): the bill''s client first, then the bill row,\n  -- the order edit_sale and the replay use (no lock inversion).\n  IF NOT public._lock_sale_client(p_id, CASE WHEN v_admin THEN NULL ELSE v_tenant END) THEN NULL; END IF;\n  SELECT * INTO v_sale FROM public.sales\n   WHERE id = p_id AND (v_admin OR tenant_id = v_tenant)\n   FOR UPDATE;\n  -- 20270237: the client the locked row names (held already: no wait). An\n  -- IF, not PERFORM: FOUND still says whether the bill was found.\n  IF NOT public._lock_sale_client(p_id, CASE WHEN v_admin THEN NULL ELSE v_tenant END) THEN NULL; END IF;\n',
    E'  SELECT * INTO v_sale FROM public.sales\n   WHERE id = p_id AND (v_admin OR tenant_id = v_tenant)\n   FOR UPDATE;\n',
    'confirm_upi_sale');
  EXECUTE v_def;

  v_def := pg_temp.sw_20270237(pg_get_functiondef('public.reverse_sale_collection(text,text,numeric,text,text)'::regprocedure),
    E'  -- client_lock_order (20270237): the bill''s client first, then the bill row,\n  -- the order edit_sale and the replay use (no lock inversion).\n  IF NOT public._lock_sale_client(p_sale_id, NULL) THEN NULL; END IF;\n  SELECT * INTO v_sale FROM public.sales WHERE id = p_sale_id FOR UPDATE;\n  -- 20270237: the client the locked row names (held already: no wait). An\n  -- IF, not PERFORM: FOUND still says whether the bill was found.\n  IF NOT public._lock_sale_client(p_sale_id, NULL) THEN NULL; END IF;\n',
    E'  SELECT * INTO v_sale FROM public.sales WHERE id = p_sale_id FOR UPDATE;\n',
    'reverse_sale_collection');
  EXECUTE v_def;

  v_def := pg_temp.sw_20270237(pg_get_functiondef('public.delete_sale(text,uuid,uuid)'::regprocedure),
    E'  -- client_lock_order (20270237): the bill''s client first, then the bill row,\n  -- the order edit_sale and the replay use (no lock inversion).\n  IF NOT public._lock_sale_client(p_id, p_tenant_id) THEN NULL; END IF;\n  SELECT id, tenant_id, deleted_at, invoice_id INTO v_sale\n    FROM public.sales WHERE id = p_id AND tenant_id = p_tenant_id\n   FOR UPDATE;\n  -- 20270237: the client the locked row names (held already: no wait). An\n  -- IF, not PERFORM: FOUND still says whether the bill was found.\n  IF NOT public._lock_sale_client(p_id, p_tenant_id) THEN NULL; END IF;\n',
    E'  SELECT id, tenant_id, deleted_at, invoice_id INTO v_sale\n    FROM public.sales WHERE id = p_id AND tenant_id = p_tenant_id\n   FOR UPDATE;\n',
    'delete_sale');
  EXECUTE v_def;

  v_def := pg_temp.sw_20270237(pg_get_functiondef('public.settle_sale_payment(text,numeric,uuid,text,date,text)'::regprocedure),
    E'  -- client_lock_order (20270237): the bill''s client first, then the bill row,\n  -- the order edit_sale and the replay use (no lock inversion).\n  IF NOT public._lock_sale_client(p_sale_id, p_tenant_id) THEN NULL; END IF;\n  SELECT * INTO v_sale\n    FROM public.sales\n   WHERE id = p_sale_id AND tenant_id = p_tenant_id\n   FOR UPDATE;\n  -- 20270237: the client the locked row names (held already: no wait). An\n  -- IF, not PERFORM: FOUND still says whether the bill was found.\n  IF NOT public._lock_sale_client(p_sale_id, p_tenant_id) THEN NULL; END IF;\n',
    E'  SELECT * INTO v_sale\n    FROM public.sales\n   WHERE id = p_sale_id AND tenant_id = p_tenant_id\n   FOR UPDATE;\n',
    'settle_sale_payment');
  EXECUTE v_def;

  v_def := pg_temp.sw_20270237(pg_get_functiondef('public.till_void_sale(text,text)'::regprocedure),
    E'  -- client_lock_order (20270237): the bill''s client first, then the bill row,\n  -- the order edit_sale and the replay use (no lock inversion).\n  IF NOT public._lock_sale_client(p_sale_id, v_tenant) THEN NULL; END IF;\n  SELECT id, bill_no, voided_at INTO v_sale FROM public.sales WHERE id = p_sale_id AND tenant_id = v_tenant\n   FOR UPDATE;  -- void_sale_row_lock (20270232)\n  -- 20270237: the client the locked row names (held already: no wait). An\n  -- IF, not PERFORM: FOUND still says whether the bill was found.\n  IF NOT public._lock_sale_client(p_sale_id, v_tenant) THEN NULL; END IF;\n',
    E'  SELECT id, bill_no, voided_at INTO v_sale FROM public.sales WHERE id = p_sale_id AND tenant_id = v_tenant\n   FOR UPDATE;  -- void_sale_row_lock (20270232)\n',
    'till_void_sale');
  EXECUTE v_def;

  v_def := pg_temp.sw_20270237(pg_get_functiondef('public.unvoid_sale(text,numeric,uuid)'::regprocedure),
    E'  -- client_lock_order (20270237): the bill''s client first, then the bill row,\n  -- the order edit_sale and the replay use (no lock inversion).\n  IF NOT public._lock_sale_client(p_id, NULL) THEN NULL; END IF;\n  SELECT * INTO v_sale FROM public.sales WHERE id = p_id FOR UPDATE;  -- 20270228\n  -- 20270237: the client the locked row names (held already: no wait). An\n  -- IF, not PERFORM: FOUND still says whether the bill was found.\n  IF NOT public._lock_sale_client(p_id, NULL) THEN NULL; END IF;\n',
    E'  SELECT * INTO v_sale FROM public.sales WHERE id = p_id FOR UPDATE;  -- 20270228\n',
    'unvoid_sale');
  EXECUTE v_def;

  v_def := pg_temp.sw_20270237(pg_get_functiondef('public.void_sale(text,text,uuid)'::regprocedure),
    E'  -- client_lock_order (20270237): the bill''s client first, then the bill row,\n  -- the order edit_sale and the replay use (no lock inversion).\n  IF NOT public._lock_sale_client(p_id, NULL) THEN NULL; END IF;\n  SELECT * INTO v_sale FROM public.sales WHERE id = p_id FOR UPDATE;  -- void_sale_row_lock (20270232)\n  -- 20270237: the client the locked row names (held already: no wait). An\n  -- IF, not PERFORM: FOUND still says whether the bill was found.\n  IF NOT public._lock_sale_client(p_id, NULL) THEN NULL; END IF;\n',
    E'  SELECT * INTO v_sale FROM public.sales WHERE id = p_id FOR UPDATE;  -- void_sale_row_lock (20270232)\n',
    'void_sale');
  EXECUTE v_def;

  DROP FUNCTION pg_temp.sw_20270237(text, text, text, text);

  IF EXISTS (SELECT 1 FROM pg_proc WHERE pronamespace = 'public'::regnamespace
              AND proname IN ('void_sale', 'unvoid_sale', 'till_void_sale', 'settle_sale_payment', 'delete_sale', 'reverse_sale_collection', 'confirm_upi_sale', 'process_sales_return', 'delete_client_payment', 'edit_client_payment', 'dispatch_sale', 'reverse_sales_return') AND prosrc LIKE '%20270237%') THEN
    RAISE EXCEPTION 'undo 20270237: a body still carries 20270237';
  END IF;
  DROP FUNCTION public._lock_sale_client(text, uuid);
  DROP FUNCTION public._lock_client(uuid, text);
  NOTIFY pgrst, 'reload schema';
END
$undo$;
