-- Close six access holes found on production on 6 Dec 2026.
--
--   1. client_payments.tenant_insert was WITH CHECK (true): any signed-in user
--      could insert a payment into any shop. Now the same check as
--      supplier_payments.tenant_insert (and 31 other shop tables): the row's
--      shop is the caller's shop, or the caller is a global admin.
--   2. supplier_payments.tenant_delete let any member hard-delete. Now the
--      same rule as client_payments.tenant_delete (and 23 other money tables):
--      the shop's owner, or a global admin. No app hard-deletes a supplier
--      payment: the web deletes through delete_supplier_payment (SECURITY
--      DEFINER, a soft delete), the phone does not delete them, and a restore
--      runs as the owner of the functions, so neither is touched by RLS.
--   3. dispatch_sale(text, uuid) moved stock for any sale id, for anyone,
--      signed in or not. The web calls it signed in (useSales.dispatchSale).
--      Now: not callable signed out, and the sale must belong to the caller's
--      shop (or the caller is a global admin).
--   4. enqueue_irn_request(text, uuid) took the shop from p_user_id, which the
--      caller chooses, and was callable signed out. The web and the phone call
--      it signed in with their own user id. Now: not callable signed out, and
--      p_user_id must be the caller (or the caller is a global admin).
--   5. Nine snapshot tables (copies of real shop rows taken before past data
--      fixes) had RLS off and full client grants. Now RLS on, no policy, no
--      client grants. postgres and service_role keep access. Nothing reads
--      them but people running SQL as postgres; backups skip '_' tables.
--   6. schema_signature() and audit_function_overloads() were callable
--      signed out. Only CI calls them, with the service key. Now service_role
--      only. (chore/level-dev-with-prod's 20270130 replaces schema_signature's
--      body and makes the same REVOKE; either order gives the same result.)
--
-- Function signatures, SECURITY, owner and settings are unchanged. Bodies are
-- replaced only after checking they are still exactly the bodies read from
-- production on 6 Dec 2026, and checked again after.
-- No new triggers. Apply to dev and to prod (the drift check compares grants
-- and policies).

-- ── 0. the live bodies are still the ones this was written against ─────────
DO $pre$
BEGIN
  IF md5(pg_get_functiondef('public.dispatch_sale(text, uuid)'::regprocedure))
       <> '2ae1aeb6a4c4d4177351410ab55fafbb' THEN
    RAISE EXCEPTION 'dispatch_sale changed since 6 Dec 2026; re-read it before applying';
  END IF;
  IF md5(pg_get_functiondef('public.enqueue_irn_request(text, uuid)'::regprocedure))
       <> '3b3a5f357f3767437d628b957aacfb05' THEN
    RAISE EXCEPTION 'enqueue_irn_request changed since 6 Dec 2026; re-read it before applying';
  END IF;
END
$pre$;

-- ── 1. client_payments: insert only into your own shop ──────────────────────
DROP POLICY IF EXISTS tenant_insert ON public.client_payments;
CREATE POLICY tenant_insert ON public.client_payments FOR INSERT
  WITH CHECK ((tenant_id = (SELECT public.current_tenant_id())) OR (SELECT public.is_global_admin()));

-- ── 2. supplier_payments: hard delete is the owner's ────────────────────────
DROP POLICY IF EXISTS tenant_delete ON public.supplier_payments;
CREATE POLICY tenant_delete ON public.supplier_payments FOR DELETE
  USING (((tenant_id = (SELECT public.current_tenant_id())) AND (SELECT public.is_tenant_admin()))
         OR (SELECT public.is_global_admin()));

-- ── 3. dispatch_sale: signed in, own shop ───────────────────────────────────
CREATE OR REPLACE FUNCTION public.dispatch_sale(p_sale_id text, p_user_id uuid DEFAULT NULL::uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
DECLARE
  v_sale           RECORD;
  item             RECORD;
  v_source_location UUID;
BEGIN
  SELECT * INTO v_sale FROM public.sales WHERE id = p_sale_id LIMIT 1;

  IF v_sale IS NULL THEN
    RAISE EXCEPTION 'Sale not found: %', p_sale_id;
  END IF;

  -- Only someone in the sale's shop (or a global admin) moves its stock.
  -- IS DISTINCT FROM: a caller with no shop (NULL) is refused too.
  IF v_sale.tenant_id IS DISTINCT FROM public.current_tenant_id() AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Access denied' USING ERRCODE = '42501';
  END IF;

  IF v_sale.fulfillment_status != 'PENDING_DISPATCH' THEN
    RAISE EXCEPTION 'Sale % is not pending dispatch (status: %)', p_sale_id, v_sale.fulfillment_status;
  END IF;

  SELECT id INTO v_source_location
  FROM public.inventory_locations
  WHERE tenant_id = v_sale.tenant_id AND type = 'WAREHOUSE'
  ORDER BY created_at ASC NULLS LAST LIMIT 1;

  FOR item IN SELECT * FROM jsonb_to_recordset(v_sale.items) AS x(id TEXT, quantity NUMERIC, name TEXT) LOOP
    INSERT INTO public.inventory_balances (location_id, product_id, quantity, tenant_id)
    VALUES (v_source_location, item.id, 0, v_sale.tenant_id)
    ON CONFLICT (location_id, product_id, tenant_id) DO NOTHING;

    UPDATE public.inventory_balances
    SET quantity = GREATEST(0, quantity - item.quantity), updated_at = NOW()
    WHERE location_id = v_source_location AND product_id = item.id AND tenant_id = v_sale.tenant_id;

    -- products.stock is derived from inventory_balances by trg_sync_product_stock; a second writer here double-counted the movement.

    INSERT INTO public.movement_log (id, date, product_id, product_name, type, quantity, reason, user_id, tenant_id)
    VALUES (
      gen_random_uuid()::text, to_char(NOW(),'YYYY-MM-DD'), item.id, item.name,
      'OUT', item.quantity, 'Dispatched: ' || p_sale_id, p_user_id, v_sale.tenant_id
    );
  END LOOP;

  UPDATE public.sales SET fulfillment_status = 'DISPATCHED' WHERE id = p_sale_id;
END;
$function$;

REVOKE ALL ON FUNCTION public.dispatch_sale(text, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.dispatch_sale(text, uuid) TO authenticated, service_role;

-- ── 4. enqueue_irn_request: signed in, as yourself ──────────────────────────
CREATE OR REPLACE FUNCTION public.enqueue_irn_request(p_invoice_id text, p_user_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE v_tenant_id uuid; v_invoice record; v_existing record; v_job_id text;
BEGIN
  -- The shop comes from p_user_id, so it must be the caller (or a global admin).
  IF p_user_id IS DISTINCT FROM auth.uid() AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Access denied' USING ERRCODE = '42501';
  END IF;
  SELECT tenant_id INTO v_tenant_id FROM public.users WHERE id = p_user_id::text LIMIT 1;
  IF v_tenant_id IS NULL THEN RAISE EXCEPTION 'User has no tenant'; END IF;
  SELECT * INTO v_invoice FROM public.invoices WHERE id = p_invoice_id AND tenant_id = v_tenant_id LIMIT 1;
  IF NOT FOUND THEN RAISE EXCEPTION 'Invoice % not found', p_invoice_id; END IF;
  SELECT * INTO v_existing FROM public.e_invoice_irn
    WHERE invoice_id = p_invoice_id AND status IN ('PENDING','PROCESSING','SUCCESS')
    ORDER BY created_at DESC LIMIT 1;
  IF FOUND THEN
    RETURN jsonb_build_object('id', v_existing.id, 'status', v_existing.status, 'already_existed', true);
  END IF;
  v_job_id := 'IRN-' || REPLACE(gen_random_uuid()::text,'-','');
  INSERT INTO public.e_invoice_irn (id, tenant_id, invoice_id, status, next_attempt_at, request_payload)
  VALUES (v_job_id, v_tenant_id, p_invoice_id, 'PENDING', now(),
    jsonb_build_object('invoice_id', v_invoice.id, 'invoice_number', v_invoice.invoice_number,
      'invoice_date', v_invoice.invoice_date, 'grand_total', v_invoice.grand_total,
      'taxable_amount', v_invoice.taxable_amount, 'items', v_invoice.items,
      'client_id', v_invoice.client_id, 'client_name', v_invoice.client_name));
  UPDATE public.invoices SET irn_status='PENDING' WHERE id=p_invoice_id;
  RETURN jsonb_build_object('id', v_job_id, 'status', 'PENDING', 'already_existed', false);
END; $function$;

REVOKE ALL ON FUNCTION public.enqueue_irn_request(text, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.enqueue_irn_request(text, uuid) TO authenticated, service_role;

-- ── 5. snapshot tables: closed to clients, kept ─────────────────────────────
DO $snap$
DECLARE t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['_phase5_sales_items_snapshot', '_gst_none_gl_snapshot',
                           '_voided_sale_gl_snapshot', '_return_cogs_gl_snapshot',
                           '_orphan_journal_snapshot', '_phase5b_snapshot',
                           '_phase5b_lines_snapshot', '_phase5b_fn_snapshot',
                           '_replay_guard_snapshot'] LOOP
    -- dev may not have every one of them
    IF to_regclass('public.' || quote_ident(t)) IS NOT NULL THEN
      EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', t);
      EXECUTE format('REVOKE ALL ON TABLE public.%I FROM PUBLIC, anon, authenticated', t);
      EXECUTE format('GRANT ALL ON TABLE public.%I TO service_role', t);
    END IF;
  END LOOP;
END
$snap$;

-- ── 6. CI-only functions: service role only ─────────────────────────────────
REVOKE ALL ON FUNCTION public.schema_signature() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.schema_signature() TO service_role;
REVOKE ALL ON FUNCTION public.audit_function_overloads() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.audit_function_overloads() TO service_role;

-- ── 7. what was meant is what landed ────────────────────────────────────────
DO $post$
DECLARE t text;
BEGIN
  IF md5((SELECT prosrc FROM pg_proc WHERE oid = 'public.dispatch_sale(text, uuid)'::regprocedure))
       <> 'ad58fc72a1082f8911899c40116d8b79' THEN
    RAISE EXCEPTION 'dispatch_sale body is not the tested one';
  END IF;
  IF md5((SELECT prosrc FROM pg_proc WHERE oid = 'public.enqueue_irn_request(text, uuid)'::regprocedure))
       <> '528cd08ecbcc35470259e4345c8a33ea' THEN
    RAISE EXCEPTION 'enqueue_irn_request body is not the tested one';
  END IF;
  IF has_function_privilege('anon', 'public.dispatch_sale(text, uuid)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.enqueue_irn_request(text, uuid)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.schema_signature()', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.schema_signature()', 'EXECUTE')
     OR has_function_privilege('anon', 'public.audit_function_overloads()', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.audit_function_overloads()', 'EXECUTE') THEN
    RAISE EXCEPTION 'a function is still callable by a client it was closed to';
  END IF;
  IF NOT has_function_privilege('authenticated', 'public.dispatch_sale(text, uuid)', 'EXECUTE')
     OR NOT has_function_privilege('authenticated', 'public.enqueue_irn_request(text, uuid)', 'EXECUTE')
     OR NOT has_function_privilege('service_role', 'public.schema_signature()', 'EXECUTE')
     OR NOT has_function_privilege('service_role', 'public.audit_function_overloads()', 'EXECUTE') THEN
    RAISE EXCEPTION 'a legitimate caller lost EXECUTE';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_policies WHERE schemaname = 'public' AND tablename = 'client_payments'
              AND cmd = 'INSERT' AND with_check = 'true') THEN
    RAISE EXCEPTION 'client_payments still has an open insert policy';
  END IF;
  FOR t IN SELECT c.relname FROM pg_class c
            WHERE c.relnamespace = 'public'::regnamespace AND c.relname IN
                  ('_phase5_sales_items_snapshot', '_gst_none_gl_snapshot', '_voided_sale_gl_snapshot',
                   '_return_cogs_gl_snapshot', '_orphan_journal_snapshot', '_phase5b_snapshot',
                   '_phase5b_lines_snapshot', '_phase5b_fn_snapshot', '_replay_guard_snapshot') LOOP
    IF NOT (SELECT relrowsecurity FROM pg_class WHERE oid = ('public.' || quote_ident(t))::regclass)
       OR has_table_privilege('anon', 'public.' || quote_ident(t), 'SELECT')
       OR has_table_privilege('authenticated', 'public.' || quote_ident(t), 'SELECT') THEN
      RAISE EXCEPTION '% is still open to clients', t;
    END IF;
  END LOOP;
END
$post$;
