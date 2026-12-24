-- ==============================================================
-- 20270237 client_lock_order
-- ==============================================================
-- Ships with 20270233 (needs it), after 20270228, 20270230 and 20270232:
-- it rewrites their bodies by anchor swap.
--
-- 20270233 made edit_sale and _fifo_replay_client_payments take a lock per
-- client (pg_advisory_xact_lock on 'client:<tenant>:<client>') BEFORE any
-- bill row. Functions that lock a bill row first and then reach the replay
-- (through the sales trigger, or a payment delete/edit) took the two locks
-- the other way round: two sessions on the same client could deadlock
-- (40P01, measured by the Tester 2/2: edit_sale against void_sale).
--
-- Now every one of them takes the bill's client first:
--   void_sale, unvoid_sale, till_void_sale, settle_sale_payment,
--   delete_sale, reverse_sale_collection, confirm_upi_sale: read the bill's
--   client without a lock, lock the client, take the row lock, then lock
--   the client the locked row names (the same one: already held, no wait;
--   a client changed in between is locked then);
--   process_sales_return: the client before its first row lock on the bill;
--   delete_client_payment, edit_client_payment: the payment's client before
--   the payment row;
--   dispatch_sale, reverse_sales_return: these never reach the replay (they
--   change only the fulfilment status / the cost on the bill), but they hold
--   the bill row and then write the client's row (the balance is re-summed on
--   every bill write). An edit that replays twice holds the client's row and
--   then wants bill rows, so the same two sessions could still deadlock.
-- Only a bill of a real client is locked (walk-in bills: nothing). Nothing
-- else in the bodies changes: one call alone does what it did.
-- Two helpers, not callable by app users:
--   _lock_client(tenant, client), _lock_sale_client(bill, tenant).
--
-- Undo: supabase/tests/client_lock_order_undo.sql (exact reverse).

DO $mig$
DECLARE
  v_def text;
BEGIN
  PERFORM set_config('lock_timeout', '10s', true);
  IF to_regprocedure('public._lock_client(uuid, text)') IS NOT NULL THEN
    RAISE EXCEPTION '20270237: already applied';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_proc WHERE pronamespace = 'public'::regnamespace
                  AND proname = '_fifo_replay_client_payments' AND prosrc LIKE '%20270233%') THEN
    RAISE EXCEPTION '20270237 needs 20270233 (the replay takes the same client lock)';
  END IF;
  EXECUTE $ddl$
    -- client_lock_order (20270237): one lock per client of a shop. The key is the one edit_sale
    -- and _fifo_replay_client_payments take (20270233). Nothing for a bill
    -- with no client (walk-in, or a name that is not a client).
    CREATE FUNCTION public._lock_client(p_tenant uuid, p_client text)
    RETURNS void LANGUAGE plpgsql SET search_path = '' AS $f$
    BEGIN
      IF p_tenant IS NULL OR p_client IS NULL THEN RETURN; END IF;
      IF NOT EXISTS (SELECT 1 FROM public.clients WHERE id = p_client AND tenant_id = p_tenant) THEN RETURN; END IF;
      PERFORM pg_advisory_xact_lock(hashtextextended('client:' || p_tenant::text || ':' || p_client, 0));
    END $f$
  $ddl$;
  EXECUTE $ddl$
    -- The bill's client, read without a row lock (tenant NULL: by id only;
    -- bill ids are unique). Called again after the row lock: the same client
    -- is already held (no wait); a client changed in between is locked then.
    -- Returns true, so callers can take it in an IF and keep their FOUND.
    CREATE FUNCTION public._lock_sale_client(p_sale_id text, p_tenant uuid)
    RETURNS boolean LANGUAGE plpgsql SET search_path = '' AS $f$
    DECLARE v_t uuid; v_c text;
    BEGIN
      IF p_sale_id IS NULL THEN RETURN true; END IF;
      SELECT s.tenant_id, s."shopId" INTO v_t, v_c FROM public.sales s
       WHERE s.id = p_sale_id AND (p_tenant IS NULL OR s.tenant_id = p_tenant);
      PERFORM public._lock_client(v_t, v_c);
      RETURN true;
    END $f$
  $ddl$;
  REVOKE ALL ON FUNCTION public._lock_client(uuid, text) FROM PUBLIC, anon, authenticated;
  REVOKE ALL ON FUNCTION public._lock_sale_client(text, uuid) FROM PUBLIC, anon, authenticated;
  GRANT EXECUTE ON FUNCTION public._lock_client(uuid, text) TO service_role;
  GRANT EXECUTE ON FUNCTION public._lock_sale_client(text, uuid) TO service_role;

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

  v_def := pg_temp.sw_20270237(pg_get_functiondef('public.void_sale(text,text,uuid)'::regprocedure),
    E'  SELECT * INTO v_sale FROM public.sales WHERE id = p_id FOR UPDATE;  -- void_sale_row_lock (20270232)\n',
    E'  -- client_lock_order (20270237): the bill''s client first, then the bill row,\n  -- the order edit_sale and the replay use (no lock inversion).\n  IF NOT public._lock_sale_client(p_id, NULL) THEN NULL; END IF;\n  SELECT * INTO v_sale FROM public.sales WHERE id = p_id FOR UPDATE;  -- void_sale_row_lock (20270232)\n  -- 20270237: the client the locked row names (held already: no wait). An\n  -- IF, not PERFORM: FOUND still says whether the bill was found.\n  IF NOT public._lock_sale_client(p_id, NULL) THEN NULL; END IF;\n',
    'void_sale');
  EXECUTE v_def;

  v_def := pg_temp.sw_20270237(pg_get_functiondef('public.unvoid_sale(text,numeric,uuid)'::regprocedure),
    E'  SELECT * INTO v_sale FROM public.sales WHERE id = p_id FOR UPDATE;  -- 20270228\n',
    E'  -- client_lock_order (20270237): the bill''s client first, then the bill row,\n  -- the order edit_sale and the replay use (no lock inversion).\n  IF NOT public._lock_sale_client(p_id, NULL) THEN NULL; END IF;\n  SELECT * INTO v_sale FROM public.sales WHERE id = p_id FOR UPDATE;  -- 20270228\n  -- 20270237: the client the locked row names (held already: no wait). An\n  -- IF, not PERFORM: FOUND still says whether the bill was found.\n  IF NOT public._lock_sale_client(p_id, NULL) THEN NULL; END IF;\n',
    'unvoid_sale');
  EXECUTE v_def;

  v_def := pg_temp.sw_20270237(pg_get_functiondef('public.till_void_sale(text,text)'::regprocedure),
    E'  SELECT id, bill_no, voided_at INTO v_sale FROM public.sales WHERE id = p_sale_id AND tenant_id = v_tenant\n   FOR UPDATE;  -- void_sale_row_lock (20270232)\n',
    E'  -- client_lock_order (20270237): the bill''s client first, then the bill row,\n  -- the order edit_sale and the replay use (no lock inversion).\n  IF NOT public._lock_sale_client(p_sale_id, v_tenant) THEN NULL; END IF;\n  SELECT id, bill_no, voided_at INTO v_sale FROM public.sales WHERE id = p_sale_id AND tenant_id = v_tenant\n   FOR UPDATE;  -- void_sale_row_lock (20270232)\n  -- 20270237: the client the locked row names (held already: no wait). An\n  -- IF, not PERFORM: FOUND still says whether the bill was found.\n  IF NOT public._lock_sale_client(p_sale_id, v_tenant) THEN NULL; END IF;\n',
    'till_void_sale');
  EXECUTE v_def;

  v_def := pg_temp.sw_20270237(pg_get_functiondef('public.settle_sale_payment(text,numeric,uuid,text,date,text)'::regprocedure),
    E'  SELECT * INTO v_sale\n    FROM public.sales\n   WHERE id = p_sale_id AND tenant_id = p_tenant_id\n   FOR UPDATE;\n',
    E'  -- client_lock_order (20270237): the bill''s client first, then the bill row,\n  -- the order edit_sale and the replay use (no lock inversion).\n  IF NOT public._lock_sale_client(p_sale_id, p_tenant_id) THEN NULL; END IF;\n  SELECT * INTO v_sale\n    FROM public.sales\n   WHERE id = p_sale_id AND tenant_id = p_tenant_id\n   FOR UPDATE;\n  -- 20270237: the client the locked row names (held already: no wait). An\n  -- IF, not PERFORM: FOUND still says whether the bill was found.\n  IF NOT public._lock_sale_client(p_sale_id, p_tenant_id) THEN NULL; END IF;\n',
    'settle_sale_payment');
  EXECUTE v_def;

  v_def := pg_temp.sw_20270237(pg_get_functiondef('public.delete_sale(text,uuid,uuid)'::regprocedure),
    E'  SELECT id, tenant_id, deleted_at, invoice_id INTO v_sale\n    FROM public.sales WHERE id = p_id AND tenant_id = p_tenant_id\n   FOR UPDATE;\n',
    E'  -- client_lock_order (20270237): the bill''s client first, then the bill row,\n  -- the order edit_sale and the replay use (no lock inversion).\n  IF NOT public._lock_sale_client(p_id, p_tenant_id) THEN NULL; END IF;\n  SELECT id, tenant_id, deleted_at, invoice_id INTO v_sale\n    FROM public.sales WHERE id = p_id AND tenant_id = p_tenant_id\n   FOR UPDATE;\n  -- 20270237: the client the locked row names (held already: no wait). An\n  -- IF, not PERFORM: FOUND still says whether the bill was found.\n  IF NOT public._lock_sale_client(p_id, p_tenant_id) THEN NULL; END IF;\n',
    'delete_sale');
  EXECUTE v_def;

  v_def := pg_temp.sw_20270237(pg_get_functiondef('public.reverse_sale_collection(text,text,numeric,text,text)'::regprocedure),
    E'  SELECT * INTO v_sale FROM public.sales WHERE id = p_sale_id FOR UPDATE;\n',
    E'  -- client_lock_order (20270237): the bill''s client first, then the bill row,\n  -- the order edit_sale and the replay use (no lock inversion).\n  IF NOT public._lock_sale_client(p_sale_id, NULL) THEN NULL; END IF;\n  SELECT * INTO v_sale FROM public.sales WHERE id = p_sale_id FOR UPDATE;\n  -- 20270237: the client the locked row names (held already: no wait). An\n  -- IF, not PERFORM: FOUND still says whether the bill was found.\n  IF NOT public._lock_sale_client(p_sale_id, NULL) THEN NULL; END IF;\n',
    'reverse_sale_collection');
  EXECUTE v_def;

  v_def := pg_temp.sw_20270237(pg_get_functiondef('public.confirm_upi_sale(text)'::regprocedure),
    E'  SELECT * INTO v_sale FROM public.sales\n   WHERE id = p_id AND (v_admin OR tenant_id = v_tenant)\n   FOR UPDATE;\n',
    E'  -- client_lock_order (20270237): the bill''s client first, then the bill row,\n  -- the order edit_sale and the replay use (no lock inversion).\n  IF NOT public._lock_sale_client(p_id, CASE WHEN v_admin THEN NULL ELSE v_tenant END) THEN NULL; END IF;\n  SELECT * INTO v_sale FROM public.sales\n   WHERE id = p_id AND (v_admin OR tenant_id = v_tenant)\n   FOR UPDATE;\n  -- 20270237: the client the locked row names (held already: no wait). An\n  -- IF, not PERFORM: FOUND still says whether the bill was found.\n  IF NOT public._lock_sale_client(p_id, CASE WHEN v_admin THEN NULL ELSE v_tenant END) THEN NULL; END IF;\n',
    'confirm_upi_sale');
  EXECUTE v_def;

  v_def := pg_temp.sw_20270237(pg_get_functiondef('public.process_sales_return(text,uuid,text,text,text,text,jsonb,numeric,text,date,numeric,text)'::regprocedure),
    E'  IF p_sale_id IS NOT NULL AND jsonb_typeof(p_items) = ''array'' THEN\n    SELECT CASE WHEN jsonb_typeof(s.items) = ''array'' THEN s.items END\n',
    E'  -- client_lock_order (20270237): the bill''s client first, then the bill row,\n  -- the order edit_sale and the replay use (no lock inversion).\n  IF NOT public._lock_sale_client(p_sale_id, p_tenant_id) THEN NULL; END IF;\n  IF p_sale_id IS NOT NULL AND jsonb_typeof(p_items) = ''array'' THEN\n    SELECT CASE WHEN jsonb_typeof(s.items) = ''array'' THEN s.items END\n',
    'process_sales_return');
  EXECUTE v_def;

  v_def := pg_temp.sw_20270237(pg_get_functiondef('public.delete_client_payment(uuid,text)'::regprocedure),
    E'  SELECT amount, client_id INTO v_amount, v_client\n  FROM public.client_payments\n  WHERE id = p_payment_id AND tenant_id = p_tenant_id AND deleted_at IS NULL\n  FOR UPDATE;\n',
    E'  -- client_lock_order (20270237): the payment''s client first, then the payment row.\n  PERFORM public._lock_client(p_tenant_id, (SELECT cp.client_id FROM public.client_payments cp\n                                              WHERE cp.id = p_payment_id AND cp.tenant_id = p_tenant_id));\n  SELECT amount, client_id INTO v_amount, v_client\n  FROM public.client_payments\n  WHERE id = p_payment_id AND tenant_id = p_tenant_id AND deleted_at IS NULL\n  FOR UPDATE;\n',
    'delete_client_payment');
  EXECUTE v_def;

  v_def := pg_temp.sw_20270237(pg_get_functiondef('public.edit_client_payment(uuid,text,numeric,text,date,text)'::regprocedure),
    E'  SELECT client_id INTO v_client\n  FROM public.client_payments\n  WHERE tenant_id = p_tenant_id AND id = p_payment_id AND deleted_at IS NULL\n  FOR UPDATE;\n',
    E'  -- client_lock_order (20270237): the payment''s client first, then the payment row.\n  PERFORM public._lock_client(p_tenant_id, (SELECT cp.client_id FROM public.client_payments cp\n                                              WHERE cp.id = p_payment_id AND cp.tenant_id = p_tenant_id));\n  SELECT client_id INTO v_client\n  FROM public.client_payments\n  WHERE tenant_id = p_tenant_id AND id = p_payment_id AND deleted_at IS NULL\n  FOR UPDATE;\n',
    'edit_client_payment');
  EXECUTE v_def;

  v_def := pg_temp.sw_20270237(pg_get_functiondef('public.dispatch_sale(text,uuid)'::regprocedure),
    E'  SELECT * INTO v_sale FROM public.sales\n   WHERE id = p_sale_id AND tenant_id = v_sale.tenant_id\n   FOR UPDATE;\n',
    E'  -- client_lock_order (20270237): the bill''s client first, then the bill row,\n  -- the order edit_sale and the replay use (no lock inversion).\n  IF NOT public._lock_sale_client(p_sale_id, v_sale.tenant_id) THEN NULL; END IF;\n  SELECT * INTO v_sale FROM public.sales\n   WHERE id = p_sale_id AND tenant_id = v_sale.tenant_id\n   FOR UPDATE;\n',
    'dispatch_sale');
  EXECUTE v_def;

  v_def := pg_temp.sw_20270237(pg_get_functiondef('public.reverse_sales_return(text,uuid)'::regprocedure),
    E'  IF NOT FOUND THEN RAISE EXCEPTION ''Return % not found'', p_return_id; END IF;\n',
    E'  IF NOT FOUND THEN RAISE EXCEPTION ''Return % not found'', p_return_id; END IF;\n  -- client_lock_order (20270237): the bill''s client before the bill row, the\n  -- order edit_sale and the replay use (no lock inversion).\n  IF NOT public._lock_sale_client(v_ret.sale_id, p_tenant_id) THEN NULL; END IF;\n',
    'reverse_sales_return');
  EXECUTE v_def;

  DROP FUNCTION pg_temp.sw_20270237(text, text, text, text);

  -- Same arguments and return types: CREATE OR REPLACE keeps the grants and
  -- adds no overload.
  IF (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace
       AND proname IN ('void_sale', 'unvoid_sale', 'till_void_sale', 'settle_sale_payment', 'delete_sale', 'reverse_sale_collection', 'confirm_upi_sale', 'process_sales_return', 'delete_client_payment', 'edit_client_payment', 'dispatch_sale', 'reverse_sales_return') AND prosrc LIKE '%20270237%') <> 12 THEN
    RAISE EXCEPTION '20270237: self-check failed';
  END IF;
  NOTIFY pgrst, 'reload schema';
END
$mig$;
