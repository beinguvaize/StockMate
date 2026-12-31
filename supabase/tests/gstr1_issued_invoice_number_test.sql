-- ==============================================================
-- GSTR-1 shows the number on the issued invoice (20270250)
-- ==============================================================
-- One DO block ending in RAISE EXCEPTION ('ALL OK ...' or 'FAIL ...'), so
-- nothing persists. Throwaway shop, fresh ids.
--   n1 a bill with a GST invoice (no saved split): its number, on
--      gst_outward_rows and on get_gstr1_outward
--   n2 the bill's own number does not hide the GST invoice's number
--   n3 a bill with only its automatic invoice: the bill's own number first,
--      else the automatic invoice's number, never the internal id
--   n4 a deleted invoice's number is not used; no invoice: the bill's id
--   n5 an invoice with a saved split still gives number and figures
--   n6 NUMBER ONLY: every other column is the same with and without the
--      invoice; a return keeps its id
--   n7 one version, same settings, still closed to callers
DO $t$
DECLARE
  k text := 'GN' || substr(md5(clock_timestamp()::text || random()::text), 1, 8);
  t uuid := gen_random_uuid(); o uuid := gen_random_uuid(); w uuid := gen_random_uuid();
  c text; p text; s text; j jsonb; gst text; gno text; ano text; got text; rows0 text; rows1 text; r record; n int; ok text[] := '{}';
  lines jsonb;
  figures constant text := $q$SELECT string_agg((to_jsonb(q) - 'invoice_no')::text, '|' ORDER BY q.rec, q.kind, q.doc_id, q.rate)
    FROM public.gst_outward_rows($1, '2026-12-01', '2026-12-31') q$q$;
BEGIN
  PERFORM set_config('lock_timeout', '10s', true);
  c := k || 'C'; p := k || 'P'; s := k || '-1';
  lines := jsonb_build_array(jsonb_build_object('id', p, 'name', 'Item A', 'quantity', 1, 'rate', 45, 'taxRate', 5));
  INSERT INTO public.tenants (id, name, slug, plan, plan_paid_until)
  VALUES (t, 'Issued number ' || k, lower('issued-number-' || k), 'ENTERPRISE', now() + interval '30 days');
  INSERT INTO public.users (id, name, tenant_id, roles, status) VALUES (o::text, 'owner', t, ARRAY['OWNER'], 'ACTIVE');
  INSERT INTO public.business_profile (id, tenant_id, tax_mode, state) VALUES (k || 'BP', t, 'EXCLUSIVE', 'Kerala');
  INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance, is_default) VALUES (k || 'CASH', t, 'Cash', 'CASH', 0, true);
  INSERT INTO public.inventory_locations (id, tenant_id, name, type) VALUES (w, t, 'W', 'WAREHOUSE');
  INSERT INTO public.products (id, tenant_id, name, "costPrice", "sellingPrice", "taxRate", tax_rate) VALUES (p, t, 'Item A', 10, 45, 5, 5);
  INSERT INTO public.inventory_balances (location_id, product_id, quantity, tenant_id) VALUES (w, p, 100, t);
  INSERT INTO public.clients (id, tenant_id, name, state, gst_no) VALUES (c, t, 'Client A', 'Kerala', '32ABCDE1234F1Z5');
  PERFORM set_config('request.jwt.claims', json_build_object('sub', o, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', o::text, true);

  PERFORM public.process_sale(p_id => s, p_shop_id => c, p_items => lines, p_total_amount => 47.25, p_payment_method => 'CREDIT',
    p_payment_status => 'UNPAID', p_date => '2026-12-10', p_user_id => o, p_tenant_id => t, p_paid_amount => 0);
  INSERT INTO public.sales_returns (id, tenant_id, sale_id, client_id, total_amount, items, date)
  VALUES (k || 'R', t, s, c, 10, '[]'::jsonb, '2026-12-11');
  EXECUTE figures INTO rows0 USING t;
  SELECT invoice_number INTO ano FROM public.invoices WHERE id = 'INV-' || s;

  -- n1
  j := public.convert_sale_to_invoice(p_sale_id => s, p_user_id => o, p_client_id => c, p_client_name => 'Client A',
    p_gstin => '32ABCDE1234F1Z5', p_place_of_supply => 'Kerala');
  gst := j->>'id'; gno := j->>'invoice_number';
  SELECT q.invoice_no INTO got FROM public.gst_outward_rows(t, '2026-12-01', '2026-12-31') q WHERE q.rec = 'BILL' AND q.doc_id = s;
  IF got IS DISTINCT FROM gno THEN RAISE EXCEPTION 'FAIL n1: the return says %, the invoice says %', got, gno; END IF;
  IF position('"' || gno || '"' in public.get_gstr1_outward(t, '2026-12-01', '2026-12-31')::text) = 0 THEN
    RAISE EXCEPTION 'FAIL n1: get_gstr1_outward does not carry %', gno;
  END IF;
  ok := ok || 'n1 GST invoice number'::text;

  -- n6
  EXECUTE figures INTO rows1 USING t;
  IF rows0 IS NULL OR rows1 IS DISTINCT FROM rows0 THEN RAISE EXCEPTION 'FAIL n6: % -> %', rows0, rows1; END IF;
  SELECT q.invoice_no INTO got FROM public.gst_outward_rows(t, '2026-12-01', '2026-12-31') q WHERE q.rec = 'BILL' AND q.kind = 'RETURN';
  IF got IS DISTINCT FROM k || 'R' THEN RAISE EXCEPTION 'FAIL n6: the return is numbered %', got; END IF;
  ok := ok || 'n6 every other column the same'::text;

  -- n2
  PERFORM set_config('app.restoring', 'on', true);  -- a saved bill number is fixed outside a restore
  UPDATE public.sales SET bill_no = 'B-77' WHERE id = s;
  PERFORM set_config('app.restoring', '', true);
  SELECT q.invoice_no INTO got FROM public.gst_outward_rows(t, '2026-12-01', '2026-12-31') q WHERE q.rec = 'BILL' AND q.doc_id = s;
  IF got IS DISTINCT FROM gno THEN RAISE EXCEPTION 'FAIL n2: %', got; END IF;
  ok := ok || 'n2 bill number does not hide it'::text;

  -- n3 (only the automatic invoice is live)
  UPDATE public.invoices SET deleted_at = now() WHERE id = gst;
  UPDATE public.invoices SET deleted_at = NULL, invoice_number = k || '-AUTO' WHERE id = 'INV-' || s;
  SELECT q.invoice_no INTO got FROM public.gst_outward_rows(t, '2026-12-01', '2026-12-31') q WHERE q.rec = 'BILL' AND q.doc_id = s;
  IF got IS DISTINCT FROM 'B-77' THEN RAISE EXCEPTION 'FAIL n3: with a bill number: %', got; END IF;
  PERFORM set_config('app.restoring', 'on', true);  -- a saved bill number is fixed outside a restore
  UPDATE public.sales SET bill_no = NULL WHERE id = s;
  PERFORM set_config('app.restoring', '', true);
  SELECT q.invoice_no INTO got FROM public.gst_outward_rows(t, '2026-12-01', '2026-12-31') q WHERE q.rec = 'BILL' AND q.doc_id = s;
  IF got IS DISTINCT FROM k || '-AUTO' THEN RAISE EXCEPTION 'FAIL n3: without a bill number: %', got; END IF;
  ok := ok || 'n3 automatic invoice'::text;

  -- n4
  UPDATE public.invoices SET deleted_at = now() WHERE id = 'INV-' || s;
  SELECT q.invoice_no INTO got FROM public.gst_outward_rows(t, '2026-12-01', '2026-12-31') q WHERE q.rec = 'BILL' AND q.doc_id = s;
  IF got IS DISTINCT FROM s THEN RAISE EXCEPTION 'FAIL n4: %', got; END IF;
  ok := ok || 'n4 deleted invoices are not used'::text;

  -- n5
  UPDATE public.invoices SET deleted_at = NULL, cgst_amount = 1.13, sgst_amount = 1.12, taxable_amount = 45 WHERE id = gst;
  SELECT * INTO r FROM public.gst_outward_rows(t, '2026-12-01', '2026-12-31') q WHERE q.rec = 'BILL' AND q.doc_id = s;
  IF (r.invoice_no, r.src, r.cgst_b, r.g) IS DISTINCT FROM (gno, 'INVOICE'::text, 1.13::numeric, 2.25::numeric) THEN
    RAISE EXCEPTION 'FAIL n5: % % % %', r.invoice_no, r.src, r.cgst_b, r.g;
  END IF;
  ok := ok || 'n5 saved split as before'::text;

  -- n7
  SELECT count(*) INTO n FROM pg_proc f WHERE f.pronamespace = 'public'::regnamespace AND f.proname = 'gst_outward_rows'
     AND NOT f.prosecdef AND f.provolatile = 's' AND f.proconfig = ARRAY['search_path=public']
     AND NOT has_function_privilege('anon', f.oid, 'EXECUTE') AND NOT has_function_privilege('authenticated', f.oid, 'EXECUTE');
  IF n <> 1 OR (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = 'gst_outward_rows') <> 1 THEN
    RAISE EXCEPTION 'FAIL n7: settings, grants or a second version';
  END IF;
  ok := ok || 'n7 settings and grants'::text;

  RAISE EXCEPTION 'ALL OK: %', array_to_string(ok, '; ');
END $t$;
