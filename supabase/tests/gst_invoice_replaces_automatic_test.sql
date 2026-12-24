-- ==============================================================
-- Make GST invoice: the bill keeps ONE live invoice (20270249)
-- ==============================================================
-- One DO block ending in RAISE EXCEPTION ('ALL OK ...' or 'FAIL ...'), so
-- nothing persists. Throwaway shop, fresh ids.
--   i1 a named client's part-paid credit bill: only the GST invoice is live,
--      the automatic one is kept but deleted, header holds the bill's GST
--   i2 what the client owes, the journals and the GST return do not move
--   i3 a second call changes nothing
--   i4 a later payment lands on the GST invoice
--   i5 a delivery moves over with its details and its van stop
--   i6 a paid bill's GST invoice does not join the Dispatch list
--   i7 the automatic invoice has an e-invoice number (or one is on its way):
--      refused, nothing written, no number used
--   i8 a walk-in bill (no automatic invoice) works as before
--   i9 GST inside the price: the header adds up
--   i10 one version of the function, same settings and grants
DO $t$
DECLARE
  k text := 'GI' || substr(md5(clock_timestamp()::text || random()::text), 1, 8);
  t uuid := gen_random_uuid(); o uuid := gen_random_uuid(); w uuid := gen_random_uuid(); rt uuid := gen_random_uuid();
  c text; p text; s text; j jsonb; gst text; a record; g record; r record; n int; c0 bigint; owe0 numeric; owe1 numeric;
  gl0 text; gl1 text; ret0 text; ret1 text; msg text; st text; ok text[] := '{}';
  lines jsonb;
BEGIN
  PERFORM set_config('lock_timeout', '10s', true);
  c := k || 'C'; p := k || 'P';
  lines := jsonb_build_array(jsonb_build_object('id', p, 'name', 'Item A', 'quantity', 1, 'rate', 45, 'taxRate', 5));
  INSERT INTO public.tenants (id, name, slug, plan, plan_paid_until)
  VALUES (t, 'One invoice ' || k, lower('one-invoice-' || k), 'ENTERPRISE', now() + interval '30 days');
  INSERT INTO public.users (id, name, tenant_id, roles, status) VALUES (o::text, 'owner', t, ARRAY['OWNER'], 'ACTIVE');
  INSERT INTO public.business_profile (id, tenant_id, tax_mode, state) VALUES (k || 'BP', t, 'EXCLUSIVE', 'Kerala');
  INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance, is_default) VALUES (k || 'CASH', t, 'Cash', 'CASH', 0, true);
  INSERT INTO public.inventory_locations (id, tenant_id, name, type) VALUES (w, t, 'W', 'WAREHOUSE');
  INSERT INTO public.products (id, tenant_id, name, "costPrice", "sellingPrice", "taxRate", tax_rate) VALUES (p, t, 'Item A', 10, 45, 5, 5);
  INSERT INTO public.inventory_balances (location_id, product_id, quantity, tenant_id) VALUES (w, p, 100, t);
  INSERT INTO public.clients (id, tenant_id, name, state, gst_no) VALUES (c, t, 'Client A', 'Kerala', '32ABCDE1234F1Z5');
  PERFORM set_config('request.jwt.claims', json_build_object('sub', o, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', o::text, true);

  -- i1
  s := k || '-1';
  PERFORM public.process_sale(p_id => s, p_shop_id => c, p_items => lines, p_total_amount => 47.25, p_payment_method => 'CREDIT',
    p_payment_status => 'PARTIAL', p_date => '2026-12-10', p_user_id => o, p_tenant_id => t, p_paid_amount => 10);
  SELECT * INTO a FROM public.invoices WHERE id = 'INV-' || s AND deleted_at IS NULL;
  IF a.id IS NULL THEN RAISE EXCEPTION 'FAIL setup: the bill has no automatic invoice'; END IF;
  SELECT outstanding_balance INTO owe0 FROM public.clients WHERE id = c;
  SELECT string_agg(x::text, '|' ORDER BY x::text) INTO gl0 FROM (SELECT l.account_id, sum(l.debit) d, sum(l.credit) cr FROM public.gl_lines l
    JOIN public.gl_journals h ON h.id = l.journal_id WHERE h.tenant_id = t GROUP BY 1) x;
  SELECT string_agg(concat_ws(',', q.rec, q.kind, q.total, q.g, q.taxable, q.tax, q.rate), '|' ORDER BY q.rec, q.rate) INTO ret0
    FROM public.gst_outward_rows(t, '2026-12-01', '2026-12-31') q;
  j := public.convert_sale_to_invoice(p_sale_id => s, p_user_id => o, p_client_id => c, p_client_name => 'Client A',
    p_gstin => '32ABCDE1234F1Z5', p_place_of_supply => 'Kerala');
  gst := j->>'id';
  SELECT count(*) INTO n FROM public.invoices WHERE sale_id = s AND tenant_id = t AND deleted_at IS NULL;
  IF n <> 1 THEN RAISE EXCEPTION 'FAIL i1: % live invoices for one bill', n; END IF;
  SELECT * INTO g FROM public.invoices WHERE id = gst;
  IF g.deleted_at IS NOT NULL OR (SELECT invoice_id FROM public.sales WHERE id = s) IS DISTINCT FROM gst THEN RAISE EXCEPTION 'FAIL i1: the bill does not point at its live invoice'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.invoices WHERE id = a.id AND deleted_at IS NOT NULL AND invoice_number = a.invoice_number) THEN
    RAISE EXCEPTION 'FAIL i1: the automatic invoice was not kept with its number';
  END IF;
  IF (g.taxable_amount, g.tax_total, g.grand_total, g.paid_amount, g.payment_status) IS DISTINCT FROM (45::numeric, 2.25::numeric, 47.25::numeric, 10::numeric, 'PARTIAL'::text) THEN
    RAISE EXCEPTION 'FAIL i1: header taxable %, tax %, total %, paid %, %', g.taxable_amount, g.tax_total, g.grand_total, g.paid_amount, g.payment_status;
  END IF;
  ok := ok || 'i1 one live invoice, header holds the GST'::text;

  -- i2
  SELECT outstanding_balance INTO owe1 FROM public.clients WHERE id = c;
  SELECT string_agg(x::text, '|' ORDER BY x::text) INTO gl1 FROM (SELECT l.account_id, sum(l.debit) d, sum(l.credit) cr FROM public.gl_lines l
    JOIN public.gl_journals h ON h.id = l.journal_id WHERE h.tenant_id = t GROUP BY 1) x;
  SELECT string_agg(concat_ws(',', q.rec, q.kind, q.total, q.g, q.taxable, q.tax, q.rate), '|' ORDER BY q.rec, q.rate) INTO ret1
    FROM public.gst_outward_rows(t, '2026-12-01', '2026-12-31') q;
  IF owe0 <> 37.25 OR owe1 IS DISTINCT FROM owe0 OR gl0 IS NULL OR gl1 IS DISTINCT FROM gl0 OR ret0 IS NULL OR ret1 IS DISTINCT FROM ret0 THEN
    RAISE EXCEPTION 'FAIL i2: owes % -> %, journals % -> %, GST % -> %', owe0, owe1, gl0, gl1, ret0, ret1;
  END IF;
  ok := ok || 'i2 balance, journals and GST return unchanged'::text;

  -- i3
  j := public.convert_sale_to_invoice(p_sale_id => s, p_user_id => o, p_client_id => c, p_gstin => '32ABCDE1234F1Z5');
  SELECT count(*) INTO n FROM public.invoices WHERE sale_id = s AND deleted_at IS NULL;
  IF j->>'id' <> gst OR NOT (j->>'already_existed')::boolean OR n <> 1 THEN RAISE EXCEPTION 'FAIL i3: % (% live)', j, n; END IF;
  ok := ok || 'i3 second call'::text;

  -- i4
  INSERT INTO public.client_payments (id, tenant_id, client_id, amount, date, payment_method, allocated_to)
  VALUES (k || 'PAY', t, c, 37.25, '2026-12-11', 'CASH', '[]'::jsonb);
  SELECT * INTO g FROM public.invoices WHERE id = gst;
  IF g.paid_amount <> 47.25 OR g.payment_status <> 'PAID' THEN RAISE EXCEPTION 'FAIL i4: paid %, %', g.paid_amount, g.payment_status; END IF;
  ok := ok || 'i4 payment lands on it'::text;

  -- i5
  s := k || '-2';
  PERFORM public.process_sale(p_id => s, p_shop_id => c, p_items => lines, p_total_amount => 47.25, p_payment_method => 'CREDIT',
    p_payment_status => 'UNPAID', p_date => '2026-12-10', p_user_id => o, p_tenant_id => t, p_paid_amount => 0);
  UPDATE public.invoices SET delivery_required = true, delivery_status = 'IN_TRANSIT', delivery_address = 'Market road', delivery_zone = 'North',
         delivery_date = '2026-12-12', delivery_notes = 'Ring twice', delivery_fee = 5, vehicle_route_id = rt::text, vehicle_no = 'KL-01'
   WHERE id = 'INV-' || s;
  INSERT INTO public.routes (id, tenant_id, status, date) VALUES (rt, t, 'ACTIVE', '2026-12-12');
  INSERT INTO public.route_stops (id, tenant_id, route_id, invoice_id, client_id, client_name, sequence, status, cash_collected)
  VALUES (gen_random_uuid(), t, rt, 'INV-' || s, c, 'Client A', 1, 'PENDING', 0);
  j := public.convert_sale_to_invoice(p_sale_id => s, p_user_id => o, p_client_id => c, p_gstin => '32ABCDE1234F1Z5');
  SELECT * INTO g FROM public.invoices WHERE id = j->>'id';
  IF (g.delivery_required, g.delivery_status, g.delivery_address, g.delivery_zone, g.delivery_date::text, g.delivery_notes, g.delivery_fee, g.vehicle_route_id, g.vehicle_no)
     IS DISTINCT FROM (true, 'IN_TRANSIT'::text, 'Market road'::text, 'North'::text, '2026-12-12'::text, 'Ring twice'::text, 5::numeric, rt::text, 'KL-01'::text)
     OR (SELECT invoice_id FROM public.route_stops WHERE route_id::text = rt::text) IS DISTINCT FROM g.id THEN
    RAISE EXCEPTION 'FAIL i5: delivery % % %, stop %', g.delivery_status, g.delivery_address, g.vehicle_route_id, (SELECT invoice_id FROM public.route_stops WHERE route_id::text = rt::text);
  END IF;
  ok := ok || 'i5 delivery moves over'::text;

  -- i6
  s := k || '-3';
  PERFORM public.process_sale(p_id => s, p_shop_id => c, p_items => lines, p_total_amount => 47.25, p_payment_method => 'CASH',
    p_payment_status => 'PAID', p_date => '2026-12-10', p_user_id => o, p_tenant_id => t);
  j := public.convert_sale_to_invoice(p_sale_id => s, p_user_id => o, p_client_id => c, p_gstin => '32ABCDE1234F1Z5');
  SELECT * INTO g FROM public.invoices WHERE id = j->>'id';
  IF g.delivery_status IS NOT NULL OR g.payment_status <> 'PAID' THEN RAISE EXCEPTION 'FAIL i6: delivery %, %', g.delivery_status, g.payment_status; END IF;
  ok := ok || 'i6 paid bill is not a delivery'::text;

  -- i7
  s := k || '-4';
  PERFORM public.process_sale(p_id => s, p_shop_id => c, p_items => lines, p_total_amount => 47.25, p_payment_method => 'CREDIT',
    p_payment_status => 'UNPAID', p_date => '2026-12-10', p_user_id => o, p_tenant_id => t, p_paid_amount => 0);
  SELECT sum(last_number) INTO c0 FROM public.invoice_counters WHERE tenant_id = t;
  FOREACH st IN ARRAY ARRAY['SUCCESS', 'PENDING', 'PROCESSING'] LOOP
    UPDATE public.invoices SET irn_status = st WHERE id = 'INV-' || s;
    msg := NULL;
    BEGIN PERFORM public.convert_sale_to_invoice(p_sale_id => s, p_user_id => o, p_client_id => c, p_gstin => '32ABCDE1234F1Z5');
    EXCEPTION WHEN OTHERS THEN msg := SQLERRM; END;
    IF msg IS NULL OR position('e-invoice number' in msg) = 0 THEN RAISE EXCEPTION 'FAIL i7: % gave %', st, msg; END IF;
  END LOOP;
  SELECT count(*) INTO n FROM public.invoices WHERE sale_id = s;
  IF n <> 1 OR EXISTS (SELECT 1 FROM public.invoices WHERE sale_id = s AND deleted_at IS NOT NULL)
     OR (SELECT invoice_id FROM public.sales WHERE id = s) IS NOT NULL
     OR (SELECT sum(last_number) FROM public.invoice_counters WHERE tenant_id = t) IS DISTINCT FROM c0 THEN
    RAISE EXCEPTION 'FAIL i7: something was written';
  END IF;
  ok := ok || 'i7 e-invoice number: refused'::text;

  -- i8
  s := k || '-5';
  PERFORM public.process_sale(p_id => s, p_shop_id => NULL, p_items => lines, p_total_amount => 47.25, p_payment_method => 'CASH',
    p_payment_status => 'PAID', p_date => '2026-12-10', p_user_id => o, p_tenant_id => t);
  j := public.convert_sale_to_invoice(p_sale_id => s, p_user_id => o, p_client_id => c, p_client_name => 'Client A', p_gstin => '32ABCDE1234F1Z5');
  SELECT * INTO g FROM public.invoices WHERE id = j->>'id';
  IF (SELECT count(*) FROM public.invoices WHERE sale_id = s) <> 1 OR (g.taxable_amount, g.tax_total) IS DISTINCT FROM (45::numeric, 2.25::numeric) THEN
    RAISE EXCEPTION 'FAIL i8: walk-in: taxable %, tax %', g.taxable_amount, g.tax_total;
  END IF;
  ok := ok || 'i8 walk-in bill'::text;

  -- i9
  UPDATE public.business_profile SET tax_mode = 'INCLUSIVE' WHERE tenant_id = t;
  s := k || '-6';
  PERFORM public.process_sale(p_id => s, p_shop_id => c, p_items => lines, p_total_amount => 45, p_payment_method => 'CREDIT',
    p_payment_status => 'UNPAID', p_date => '2026-12-10', p_user_id => o, p_tenant_id => t, p_paid_amount => 0);
  j := public.convert_sale_to_invoice(p_sale_id => s, p_user_id => o, p_client_id => c, p_gstin => '32ABCDE1234F1Z5');
  SELECT * INTO g FROM public.invoices WHERE id = j->>'id';
  IF (g.taxable_amount, g.tax_total, g.grand_total) IS DISTINCT FROM (42.86::numeric, 2.14::numeric, 45::numeric) THEN
    RAISE EXCEPTION 'FAIL i9: taxable %, tax %, total %', g.taxable_amount, g.tax_total, g.grand_total;
  END IF;
  ok := ok || 'i9 GST inside the price'::text;

  -- i10
  SELECT count(*) INTO n FROM pg_proc f
   WHERE f.pronamespace = 'public'::regnamespace AND f.proname = 'convert_sale_to_invoice'
     AND f.prosecdef AND f.provolatile = 'v' AND f.proconfig = ARRAY['search_path=public']
     AND has_function_privilege('authenticated', f.oid, 'EXECUTE') AND has_function_privilege('service_role', f.oid, 'EXECUTE')
     AND NOT has_function_privilege('anon', f.oid, 'EXECUTE');
  IF n <> 1 OR (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = 'convert_sale_to_invoice') <> 1 THEN
    RAISE EXCEPTION 'FAIL i10: settings, grants or a second version';
  END IF;
  ok := ok || 'i10 settings and grants'::text;

  RAISE EXCEPTION 'ALL OK: %', array_to_string(ok, '; ');
END $t$;
