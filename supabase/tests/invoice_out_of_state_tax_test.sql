-- ==============================================================
-- An out-of-state customer's invoice says so (20270251)
-- ==============================================================
-- One DO block ending in RAISE EXCEPTION ('ALL OK ...' or 'FAIL ...'), so
-- nothing persists. Throwaway shop in Kerala, fresh ids.
--   s1 the automatic invoice agrees with the GST return on the tax type:
--      other state, same state (spelled differently), no state known
--   s2 so does the GST invoice made by the button
--   s3 a walk-in bill's GST invoice: the place of supply typed in the form
--   s4 the return's figures are the same with and without the mark
--   s5 a saved split, and a mark sent with the row, are left alone
--   s6 a move to another client re-marks; a restore changes nothing
--   s7 the trigger function is closed to callers
DO $t$
DECLARE
  k text := 'OS' || substr(md5(clock_timestamp()::text || random()::text), 1, 8);
  t uuid := gen_random_uuid(); o uuid := gen_random_uuid(); w uuid := gen_random_uuid();
  p text; s text; j jsonb; b boolean; want boolean; f0 text; f1 text; r record; n int := 0; ok text[] := '{}'; lines jsonb;
BEGIN
  PERFORM set_config('lock_timeout', '10s', true);
  p := k || 'P';
  lines := jsonb_build_array(jsonb_build_object('id', p, 'name', 'Item A', 'quantity', 1, 'rate', 100, 'taxRate', 18));
  INSERT INTO public.tenants (id, name, slug, plan, plan_paid_until)
  VALUES (t, 'Out of state ' || k, lower('out-of-state-' || k), 'ENTERPRISE', now() + interval '30 days');
  INSERT INTO public.users (id, name, tenant_id, roles, status) VALUES (o::text, 'owner', t, ARRAY['OWNER'], 'ACTIVE');
  INSERT INTO public.business_profile (id, tenant_id, tax_mode, state) VALUES (k || 'BP', t, 'EXCLUSIVE', 'Kerala');
  INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance, is_default) VALUES (k || 'CASH', t, 'Cash', 'CASH', 0, true);
  INSERT INTO public.inventory_locations (id, tenant_id, name, type) VALUES (w, t, 'W', 'WAREHOUSE');
  INSERT INTO public.products (id, tenant_id, name, "costPrice", "sellingPrice", "taxRate", tax_rate) VALUES (p, t, 'Item A', 10, 100, 18, 18);
  INSERT INTO public.inventory_balances (location_id, product_id, quantity, tenant_id) VALUES (w, p, 100, t);
  INSERT INTO public.clients (id, tenant_id, name, state, gst_no) VALUES
    (k || 'OUT', t, 'Other state', 'Karnataka', '29ABCDE1234F1Z5'),
    (k || 'IN', t, 'Same state', ' kerala ', '32ABCDE1234F1Z5'),
    (k || 'NIL', t, 'No state', NULL, NULL);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', o, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', o::text, true);

  -- s1, s2, s4
  FOR r IN SELECT * FROM (VALUES ('OUT', true), ('IN', false), ('NIL', false)) v(c, inter) LOOP
    s := k || '-' || r.c;
    PERFORM public.process_sale(p_id => s, p_shop_id => k || r.c, p_items => lines, p_total_amount => 118, p_payment_method => 'CREDIT',
      p_payment_status => 'UNPAID', p_date => '2026-12-10', p_user_id => o, p_tenant_id => t, p_paid_amount => 0);
    SELECT q.inter INTO want FROM public.gst_outward_rows(t, '2026-12-01', '2026-12-31') q WHERE q.rec = 'BILL' AND q.doc_id = s;
    SELECT is_interstate INTO b FROM public.invoices WHERE id = 'INV-' || s;
    IF want IS DISTINCT FROM r.inter OR b IS DISTINCT FROM want THEN
      RAISE EXCEPTION 'FAIL s1 (%): the return says out of state %, the automatic invoice %', r.c, want, b;
    END IF;
    j := public.convert_sale_to_invoice(p_sale_id => s, p_user_id => o, p_client_id => k || r.c, p_gstin => '29ABCDE1234F1Z5');
    SELECT q.inter INTO want FROM public.gst_outward_rows(t, '2026-12-01', '2026-12-31') q WHERE q.rec = 'BILL' AND q.doc_id = s;
    SELECT is_interstate INTO b FROM public.invoices WHERE id = j->>'id';
    IF want IS DISTINCT FROM r.inter OR b IS DISTINCT FROM want THEN
      RAISE EXCEPTION 'FAIL s2 (%): the return says out of state %, the GST invoice %', r.c, want, b;
    END IF;
    SELECT string_agg(concat_ws(',', q.rec, q.total, q.g, q.taxable_b, q.cgst_b, q.igst_b, q.src, q.rate, q.taxable, q.tax, q.cgst, q.igst, q.sgst), '|' ORDER BY q.rec, q.doc_id, q.rate)
      INTO f1 FROM public.gst_outward_rows(t, '2026-12-01', '2026-12-31') q;
    UPDATE public.invoices SET is_interstate = NOT is_interstate WHERE sale_id = s;
    SELECT string_agg(concat_ws(',', q.rec, q.total, q.g, q.taxable_b, q.cgst_b, q.igst_b, q.src, q.rate, q.taxable, q.tax, q.cgst, q.igst, q.sgst), '|' ORDER BY q.rec, q.doc_id, q.rate)
      INTO f0 FROM public.gst_outward_rows(t, '2026-12-01', '2026-12-31') q;
    IF f0 IS NULL OR f0 IS DISTINCT FROM f1 THEN RAISE EXCEPTION 'FAIL s4 (%): % -> %', r.c, f1, f0; END IF;
  END LOOP;
  ok := ok || 's1 automatic invoice'::text || 's2 GST invoice'::text || 's4 figures the same'::text;

  -- s3
  FOR r IN SELECT * FROM (VALUES ('W1', 'Tamil Nadu', true), ('W2', 'Kerala', false)) v(c, pos, inter) LOOP
    s := k || '-' || r.c;
    PERFORM public.process_sale(p_id => s, p_shop_id => NULL, p_items => lines, p_total_amount => 118, p_payment_method => 'CASH',
      p_payment_status => 'PAID', p_date => '2026-12-10', p_user_id => o, p_tenant_id => t);
    j := public.convert_sale_to_invoice(p_sale_id => s, p_user_id => o, p_client_name => 'Walk-in A', p_gstin => '33ABCDE1234F1Z5', p_place_of_supply => r.pos);
    SELECT q.inter INTO want FROM public.gst_outward_rows(t, '2026-12-01', '2026-12-31') q WHERE q.rec = 'BILL' AND q.doc_id = s;
    SELECT is_interstate INTO b FROM public.invoices WHERE id = j->>'id';
    IF want IS DISTINCT FROM r.inter OR b IS DISTINCT FROM want THEN RAISE EXCEPTION 'FAIL s3 (%): return %, invoice %', r.pos, want, b; END IF;
  END LOOP;
  ok := ok || 's3 walk-in, typed place of supply'::text;

  -- s5
  INSERT INTO public.invoices (id, tenant_id, invoice_number, sale_id, client_id, cgst_amount, sgst_amount, grand_total)
  VALUES (k || 'X1', t, k || 'X1', k || '-OUT', k || 'OUT', 9, 9, 118);
  INSERT INTO public.invoices (id, tenant_id, invoice_number, sale_id, client_id, is_interstate, grand_total)
  VALUES (k || 'X2', t, k || 'X2', k || '-IN', k || 'IN', true, 118);
  IF (SELECT is_interstate FROM public.invoices WHERE id = k || 'X1') OR NOT (SELECT is_interstate FROM public.invoices WHERE id = k || 'X2') THEN
    RAISE EXCEPTION 'FAIL s5: a row with its own answer was changed';
  END IF;
  ok := ok || 's5 own answer kept'::text;

  -- s6
  UPDATE public.invoices SET client_id = k || 'OUT' WHERE id = 'INV-' || k || '-NIL';
  IF NOT (SELECT is_interstate FROM public.invoices WHERE id = 'INV-' || k || '-NIL') THEN RAISE EXCEPTION 'FAIL s6: moved out of state, not marked'; END IF;
  UPDATE public.invoices SET client_id = k || 'IN' WHERE id = 'INV-' || k || '-NIL';
  IF (SELECT is_interstate FROM public.invoices WHERE id = 'INV-' || k || '-NIL') THEN RAISE EXCEPTION 'FAIL s6: moved back, still marked'; END IF;
  PERFORM set_config('app.restoring', 'on', true);
  UPDATE public.invoices SET client_id = k || 'OUT' WHERE id = 'INV-' || k || '-NIL';
  INSERT INTO public.invoices (id, tenant_id, invoice_number, sale_id, client_id, grand_total) VALUES (k || 'X3', t, k || 'X3', k || '-OUT', k || 'OUT', 118);
  SELECT count(*) INTO n FROM public.invoices WHERE id IN ('INV-' || k || '-NIL', k || 'X3') AND is_interstate;
  PERFORM set_config('app.restoring', '', true);
  IF n <> 0 THEN RAISE EXCEPTION 'FAIL s6: a restore was changed'; END IF;
  ok := ok || 's6 client change, restore'::text;

  -- s7
  IF has_function_privilege('anon', 'public.tg_invoices_out_of_state()', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.tg_invoices_out_of_state()', 'EXECUTE') THEN
    RAISE EXCEPTION 'FAIL s7: callers may run the trigger function';
  END IF;
  ok := ok || 's7 closed to callers'::text;

  RAISE EXCEPTION 'ALL OK: %', array_to_string(ok, '; ');
END $t$;
