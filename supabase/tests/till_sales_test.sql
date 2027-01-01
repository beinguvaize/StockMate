-- ==============================================================
-- Till sales (20270184): the server side of the Rust till
-- ==============================================================
-- Side-effect-free: one DO block that ends in RAISE EXCEPTION, so it always
-- rolls back. A pass ends with 'ALL OK' and the list of checks; a failed
-- check raises 'FAIL ...'. Builds its own throwaway shops (fresh ids per
-- run). Run on DEV:  supabase db query --linked -f supabase/tests/till_sales_test.sql
--
--   a  till_bill_totals: server maths incl. half-paisa (x.xx5) cases, the
--      bill-discount split, a line discount, NONE / INCLUSIVE / EXCLUSIVE
--   b  till sale == web sale of the same cart, two identical shops: stock,
--      batches, FIFO cost, movement log, cash book, GL, invoice, client
--      balance, GST (a paid bill with a customer, then a credit bill)
--   c  the same bill again -> {duplicate:true}, nothing moves; the same id
--      with a different bill -> duplicate, payload_differs, DUPLICATE_DIFFERS
--   d  a reused bill number -> refused BILL_NO_TAKEN, kept with its payload,
--      nothing written; sent again with the right number -> accepted and the
--      refusal settles itself
--   e  stop-sale-below-zero shop: online refused NEGATIVE_STOCK_BLOCKED,
--      offline accepted + STOCK_BELOW_ZERO; credit limit: online refused
--      CREDIT_LIMIT_EXCEEDED, offline accepted + CREDIT_LIMIT_PASSED;
--      process_sale called directly still refuses (setting unset, or set to
--      another sale's id)
--   f  client total differs -> TOTAL_DIFFERS, server total booked; split
--      tender -> TENDER_BOOKED_DIFFERENTLY; wrong series / unknown till /
--      unpaid walk-in refused with their codes
--   g  void: voided, stock back; again -> duplicate; unknown bill refused
--   h  return: from the bill's own lines, stock back; again -> duplicate;
--      more than sold -> TILL_RETURN_TOO_MANY
--   i  exceptions: owner lists and resolves (idempotent); staff refused by
--      the function and sees no rows through RLS; another shop sees none
--   j  one signature per function, anon cannot execute, both tables
--      outside shop backups

CREATE OR REPLACE FUNCTION pg_temp.as_user(p_u uuid) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('sub', p_u, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', p_u::text, true);
END $$;

-- A throwaway shop: owner, staff, cash + UPI accounts, one warehouse,
-- EXCLUSIVE GST, stop-sale-below-zero ON, P1 (18%, two batches 8 and 12),
-- P2 (5%, no batch, cost 20), P3 (one unit), customer C (limit 500).
CREATE OR REPLACE FUNCTION pg_temp.mkshop(k text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE t uuid := gen_random_uuid(); u uuid := gen_random_uuid(); s uuid := gen_random_uuid(); w uuid := gen_random_uuid();
BEGIN
  PERFORM set_config('app.restoring', 'on', true);  -- no Main Warehouse from the sign-up trigger (20270309): the test makes its own places
  INSERT INTO public.tenants (id, name, slug) VALUES (t, 'Till test ' || k, lower('till-test-' || k));
  PERFORM set_config('app.restoring', '', true);
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (u::text, 'till owner', t, ARRAY['OWNER']),
                                                              (s::text, 'till staff', t, ARRAY['STAFF']);
  INSERT INTO public.business_profile (id, tenant_id, tax_mode, block_negative_stock) VALUES (k || 'BP', t, 'EXCLUSIVE', true);
  INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance, is_default)
  VALUES (k || 'CASH', t, 'Cash', 'CASH', 0, true), (k || 'UPI', t, 'UPI', 'UPI', 0, false);
  INSERT INTO public.inventory_locations (id, tenant_id, name, type) VALUES (w, t, 'W', 'WAREHOUSE');
  INSERT INTO public.products (id, tenant_id, name, "costPrice", "sellingPrice", "taxRate", tax_rate, hsn_code)
  VALUES (k || 'P1', t, 'till one', 10, 30, 18, 18, '1001'), (k || 'P2', t, 'till two', 20, 50, 5, 5, '1002'),
         (k || 'P3', t, 'till three', 5, 9, 0, 0, NULL);
  INSERT INTO public.product_batches (tenant_id, product_id, received_date, unit_cost, qty_received, qty_remaining) VALUES
    (t, k || 'P1', DATE '2026-10-01', 8, 5, 5), (t, k || 'P1', DATE '2026-10-05', 12, 5, 5);
  INSERT INTO public.inventory_balances (location_id, product_id, quantity, tenant_id)
  VALUES (w, k || 'P1', 10, t), (w, k || 'P2', 4, t), (w, k || 'P3', 1, t);
  INSERT INTO public.clients (id, tenant_id, name, credit_limit) VALUES (k || 'C', t, 'till customer', 500);
  RETURN jsonb_build_object('t', t, 'u', u, 's', s, 'w', w);
END $$;

-- Everything one sale wrote, with the shop's own id prefix taken out.
CREATE OR REPLACE FUNCTION pg_temp.fp(p_t uuid, p_k text, p_sale text) RETURNS text LANGUAGE sql AS $$
SELECT concat_ws(E'\n',
  (SELECT format('sale %s %s %s %s disc=%s cogs=%s gad=%s %s %s %s %s', "totalAmount", "paidAmount", "paymentStatus",
                 "paymentMethod", discount, "totalCogs", gst_after_discount, date, fulfillment_status, sale_type,
                 replace(COALESCE("shopId", ''), p_k, ''))
     FROM public.sales WHERE id = p_sale),
  'lines ' || (SELECT string_agg(format('%s:%s:%s:%s:%s:%s:%s', line_no, replace(product_id, p_k, ''), quantity, rate,
                                         tax_rate, line_total, COALESCE(hsn_code, '')), ' ' ORDER BY line_no)
                 FROM public.sale_items WHERE sale_id = p_sale AND deleted_at IS NULL),
  'bal ' || (SELECT string_agg(replace(product_id, p_k, '') || ':' || quantity, ' ' ORDER BY product_id)
               FROM public.inventory_balances WHERE tenant_id = p_t),
  'prod ' || (SELECT string_agg(replace(id, p_k, '') || ':' || COALESCE(stock, 0) || ':' || "costPrice", ' ' ORDER BY id)
                FROM public.products WHERE tenant_id = p_t),
  'batch ' || (SELECT string_agg(replace(product_id, p_k, '') || ':' || unit_cost || ':' || qty_remaining, ' ' ORDER BY product_id, unit_cost)
                 FROM public.product_batches WHERE tenant_id = p_t),
  'cons ' || (SELECT string_agg(replace(product_id, p_k, '') || ':' || unit_cost || ':' || qty_taken, ' ' ORDER BY product_id, unit_cost)
                FROM public.sale_batch_consumption WHERE sale_id = p_sale),
  'mov ' || (SELECT string_agg(replace(product_id, p_k, '') || ':' || type || ':' || quantity || ':' || replace(reason, p_k, ''), ' '
                               ORDER BY product_id, type, quantity)
               FROM public.movement_log WHERE tenant_id = p_t AND reason LIKE '%' || p_sale || '%'),
  'atx ' || (SELECT string_agg(direction || ':' || amount || ':' || COALESCE(mode, '') || ':' || COALESCE(note, '') || ':' || date, ' '
                               ORDER BY direction, amount)
               FROM public.account_transactions WHERE tenant_id = p_t AND ref_id IN (p_sale, 'CP-' || p_sale)),
  'gl ' || (SELECT string_agg(j.reference_type || ':' || a.code || ':' || l.debit || ':' || l.credit || ':' || j.date, ' '
                              ORDER BY j.reference_type, a.code, l.debit, l.credit)
              FROM public.gl_journals j JOIN public.gl_lines l ON l.journal_id = j.id AND l.deleted_at IS NULL
              JOIN public.gl_accounts a ON a.id = l.account_id
             WHERE j.tenant_id = p_t AND j.deleted_at IS NULL AND j.reference_id IN (p_sale, 'CP-' || p_sale)),
  'inv ' || (SELECT string_agg(grand_total || ':' || paid_amount || ':' || payment_status || ':' || COALESCE(status, '') || ':'
                               || COALESCE(delivery_status, '') || ':' || replace(COALESCE(client_id, ''), p_k, ''), ' ')
               FROM public.invoices WHERE sale_id = p_sale AND deleted_at IS NULL),
  'cp ' || (SELECT string_agg(amount || ':' || payment_method, ' ') FROM public.client_payments WHERE id = 'CP-' || p_sale),
  'cli ' || (SELECT string_agg(replace(id, p_k, '') || ':' || COALESCE(outstanding_balance, 0), ' ' ORDER BY id)
               FROM public.clients WHERE tenant_id = p_t),
  'gst ' || public.sale_gst_amount(p_sale, (SELECT tax_mode FROM public.business_profile WHERE tenant_id = p_t),
                                   (SELECT "totalAmount" FROM public.sales WHERE id = p_sale)))
$$;

CREATE OR REPLACE FUNCTION pg_temp.eq(p_label text, p_got anyelement, p_want anyelement) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF p_got IS DISTINCT FROM p_want THEN
    RAISE EXCEPTION 'FAIL %: got %, want %', p_label, p_got, p_want;
  END IF;
END $$;

DO $t$
DECLARE
  tag  text := substr(md5(gen_random_uuid()::text), 1, 6);
  ka   text; kb text; kx text;
  a    jsonb; b jsonb; x jsonb;
  ta   uuid; tb uuid; ua uuid; ub uuid; sb uuid; wb uuid;
  dev  uuid := gen_random_uuid();
  pre  text;
  fy   text;
  bdate text;
  bat  text := to_char(now() - interval '1 hour', 'YYYY-MM-DD"T"HH24:MI:SSOF');
  r    jsonb;
  bill jsonb;
  fa   text; fb text;
  n    bigint;
  v    numeric;
  ok   text[] := ARRAY[]::text[];
BEGIN
  bdate := to_char((now() - interval '1 hour') AT TIME ZONE 'Asia/Kolkata', 'YYYY-MM-DD');
  fy := right(public.current_indian_fy(bdate::date), 5);

  -- ── a. the server's maths ────────────────────────────────────────────────
  r := public.till_bill_totals('[{"qty":1,"unit_price":0.90,"gst_rate":5}]', 0, 'EXCLUSIVE');
  PERFORM pg_temp.eq('a1 EXCLUSIVE 0.945 -> 0.95', (r->>'total')::numeric, 0.95);
  r := public.till_bill_totals('[{"qty":3,"unit_price":"0.335","gst_rate":12}]', 0, 'INCLUSIVE');
  PERFORM pg_temp.eq('a2 INCLUSIVE 1.005 -> 1.01', (r->>'total')::numeric, 1.01);
  r := public.till_bill_totals('[{"qty":1,"unit_price":2.675}]', 0, 'NONE');
  PERFORM pg_temp.eq('a3 NONE 2.675 -> 2.68', (r->>'total')::numeric, 2.68);
  r := public.till_bill_totals('[{"qty":1,"unit_price":100,"gst_rate":18},{"qty":1,"unit_price":50,"gst_rate":5}]', 10, 'EXCLUSIVE');
  PERFORM pg_temp.eq('a4 shares', (r->'lines'->0->>'discount_share')::numeric || '/' || (r->'lines'->1->>'discount_share')::numeric, '6.67/3.33');
  PERFORM pg_temp.eq('a4 gst', (r->>'gst')::numeric, 19.13);
  PERFORM pg_temp.eq('a4 total 150-10+19.1329', (r->>'total')::numeric, 159.13);
  r := public.till_bill_totals('[{"qty":3,"unit_price":10,"line_discount":1}]', 0, 'NONE');
  PERFORM pg_temp.eq('a5 line discount rate', (r->'lines'->0->>'rate')::numeric, 9.6667);
  PERFORM pg_temp.eq('a5 line discount total', (r->>'total')::numeric, 29.00);
  r := public.till_bill_totals('[{"qty":1,"unit_price":100,"gst_rate":18}]', 500, 'EXCLUSIVE');
  PERFORM pg_temp.eq('a6 discount capped at the goods', (r->>'total')::numeric, 0.00);
  r := public.till_bill_totals('[{"qty":0.125,"unit_price":"41.00","gst_rate":5}]', 0, 'EXCLUSIVE');
  PERFORM pg_temp.eq('a7 fractional qty 5.125+0.25625=5.38125', (r->>'total')::numeric, 5.38);
  BEGIN
    r := public.till_bill_totals('[{"qty":-1,"unit_price":10}]', 0, 'NONE');
    RAISE EXCEPTION 'FAIL a8: negative quantity accepted';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT LIKE 'TILL_BILL_INVALID%' THEN RAISE; END IF;
  END;
  ok := ok || 'a: maths half away from zero (0.945->0.95, 1.005->1.01, 2.675->2.68), split 6.67/3.33, line discount, cap, fraction, bad line refused'::text;

  -- ── shops ────────────────────────────────────────────────────────────────
  ka := 'TSA' || tag || '-'; kb := 'TSB' || tag || '-'; kx := 'TSX' || tag || '-';
  a := pg_temp.mkshop(ka); b := pg_temp.mkshop(kb); x := pg_temp.mkshop(kx);
  ta := (a->>'t')::uuid; ua := (a->>'u')::uuid;
  tb := (b->>'t')::uuid; ub := (b->>'u')::uuid; sb := (b->>'s')::uuid; wb := (b->>'w')::uuid;
  PERFORM pg_temp.as_user(ub);
  r := public.register_device(dev, 'DESKTOP', 'Till 1');
  pre := r->>'prefix';
  PERFORM pg_temp.eq('setup prefix', pre, 'C1');

  -- ── b. till == web, a paid bill with a customer ──────────────────────────
  -- Web (posTotals): lines 210 @18% and 100 @5%, discount 10 -> shares 6.77/3.23,
  -- GST 36.5814 + 4.8385, total 341.4199 sent, process_sale rounds to 341.42.
  PERFORM pg_temp.as_user(ua);
  PERFORM public.process_sale(p_id => ka || 'S1', p_shop_id => ka || 'C',
    p_items => jsonb_build_array(
      jsonb_build_object('id', ka || 'P1', 'quantity', 7, 'name', 'till one', 'rate', 30, 'taxRate', 18, 'cess', 0, 'hsn', '1001'),
      jsonb_build_object('id', ka || 'P2', 'quantity', 2, 'name', 'till two', 'rate', 50, 'taxRate', 5, 'cess', 0, 'hsn', '1002')),
    p_total_amount => 341.4199, p_discount => 10, p_payment_method => 'CASH', p_payment_status => 'PAID',
    p_date => bdate, p_user_id => ua, p_tenant_id => ta, p_source_app => 'WEB', p_gst_after_discount => true);
  PERFORM pg_temp.as_user(ub);
  bill := jsonb_build_object('sale_id', kb || 'S1', 'device_id', dev, 'bill_no', pre || '/' || fy || '/1',
    'billed_at', bat, 'offline', false, 'customer_id', kb || 'C', 'cashier_id', ub,
    'lines', jsonb_build_array(jsonb_build_object('product_id', kb || 'P1', 'qty', 7, 'unit_price', 30, 'gst_rate', 18),
                               jsonb_build_object('product_id', kb || 'P2', 'qty', 2, 'unit_price', '50.00', 'gst_rate', 5)),
    'bill_discount', 10, 'payments', jsonb_build_array(jsonb_build_object('method', 'CASH', 'amount', 341.42)),
    'cash_tendered', 400, 'client_total', 341.42);
  r := public.till_process_sale(bill);
  PERFORM pg_temp.eq('b1 ok', r->>'ok', 'true');
  PERFORM pg_temp.eq('b1 total', (r->>'total')::numeric, 341.42);
  PERFORM pg_temp.eq('b1 no flags', r->'flags', '[]'::jsonb);
  fa := pg_temp.fp(ta, ka, ka || 'S1'); fb := pg_temp.fp(tb, kb, kb || 'S1');
  IF fa IS DISTINCT FROM fb THEN RAISE EXCEPTION E'FAIL b1: till and web differ\nWEB:\n%\nTILL:\n%', fa, fb; END IF;
  PERFORM pg_temp.eq('b1 bill no', (SELECT bill_no FROM public.sales WHERE id = kb || 'S1'), pre || '/' || fy || '/1');
  -- (the invoice is numbered by trg_invoices_a_number, as for a web bill; it does not take the bill number)
  PERFORM pg_temp.eq('b1 source', (SELECT source_app FROM public.sales WHERE id = kb || 'S1'), 'TILL');
  PERFORM pg_temp.eq('b1 tendered', (SELECT amount_received FROM public.sales WHERE id = kb || 'S1'), 400::numeric);
  PERFORM pg_temp.eq('b1 sold_at kept', (SELECT sold_at FROM public.sales WHERE id = kb || 'S1'), bat::timestamptz);
  ok := ok || ('b1: paid bill with customer, till == web: ' || md5(fb))::text;

  -- b2: a credit bill (CP / replay / AR path)
  PERFORM pg_temp.as_user(ua);
  PERFORM public.process_sale(p_id => ka || 'S2', p_shop_id => ka || 'C',
    p_items => jsonb_build_array(jsonb_build_object('id', ka || 'P2', 'quantity', 1, 'name', 'till two', 'rate', 50, 'taxRate', 5, 'cess', 0, 'hsn', '1002')),
    p_total_amount => 52.5, p_payment_method => 'CREDIT', p_payment_status => 'UNPAID',
    p_date => bdate, p_user_id => ua, p_tenant_id => ta, p_gst_after_discount => true);
  PERFORM pg_temp.as_user(ub);
  r := public.till_process_sale(jsonb_build_object('sale_id', kb || 'S2', 'device_id', dev, 'bill_no', pre || '/' || fy || '/2',
    'billed_at', bat, 'customer_id', kb || 'C',
    'lines', jsonb_build_array(jsonb_build_object('product_id', kb || 'P2', 'qty', 1, 'unit_price', 50, 'gst_rate', 5)),
    'payments', '[]'::jsonb));
  PERFORM pg_temp.eq('b2 ok', r->>'ok', 'true');
  fa := pg_temp.fp(ta, ka, ka || 'S2'); fb := pg_temp.fp(tb, kb, kb || 'S2');
  IF fa IS DISTINCT FROM fb THEN RAISE EXCEPTION E'FAIL b2: till and web differ\nWEB:\n%\nTILL:\n%', fa, fb; END IF;
  ok := ok || ('b2: credit bill, till == web: ' || md5(fb))::text;

  -- ── c. the same bill again ───────────────────────────────────────────────
  n := (SELECT count(*) FROM public.movement_log WHERE tenant_id = tb);
  r := public.till_process_sale(bill);
  PERFORM pg_temp.eq('c1 duplicate', r->>'duplicate', 'true');
  PERFORM pg_temp.eq('c1 payload same', r->>'payload_differs', 'false');
  PERFORM pg_temp.eq('c1 stored total', (r->>'total')::numeric, 341.42);
  r := public.till_process_sale(jsonb_set(bill, '{lines,0,qty}', '9'));
  PERFORM pg_temp.eq('c2 duplicate', r->>'duplicate', 'true');
  PERFORM pg_temp.eq('c2 payload differs', r->>'payload_differs', 'true');
  PERFORM pg_temp.eq('c2 flagged', (SELECT count(*) FROM public.till_bill_exceptions
                                     WHERE tenant_id = tb AND ref_id = kb || 'S1' AND kind = 'DUPLICATE_DIFFERS' AND payload IS NOT NULL), 1::bigint);
  PERFORM pg_temp.eq('c nothing moved', (SELECT count(*) FROM public.movement_log WHERE tenant_id = tb), n);
  ok := ok || 'c: repeat -> duplicate:true, nothing moved; changed repeat -> payload_differs + DUPLICATE_DIFFERS kept'::text;

  -- ── d. a reused bill number ──────────────────────────────────────────────
  bill := jsonb_build_object('sale_id', kb || 'S3', 'device_id', dev, 'bill_no', pre || '/' || fy || '/1',
    'billed_at', bat, 'lines', jsonb_build_array(jsonb_build_object('product_id', kb || 'P1', 'qty', 1, 'unit_price', 30, 'gst_rate', 18)),
    'payments', jsonb_build_array(jsonb_build_object('method', 'UPI', 'amount', 35.40)));
  r := public.till_process_sale(bill);
  PERFORM pg_temp.eq('d1 refused', r->>'code', 'BILL_NO_TAKEN');
  PERFORM pg_temp.eq('d1 nothing written', (SELECT count(*) FROM public.sales WHERE id = kb || 'S3'), 0::bigint);
  PERFORM pg_temp.eq('d1 kept', (SELECT payload FROM public.till_bill_exceptions WHERE tenant_id = tb AND ref_id = kb || 'S3' AND kind = 'REFUSED' AND status = 'OPEN'), bill);
  r := public.till_process_sale(jsonb_set(bill, '{bill_no}', to_jsonb(pre || '/' || fy || '/3')));
  PERFORM pg_temp.eq('d2 accepted', r->>'ok', 'true');
  PERFORM pg_temp.eq('d2 refusal settled', (SELECT status FROM public.till_bill_exceptions WHERE tenant_id = tb AND ref_id = kb || 'S3' AND kind = 'REFUSED'), 'RESOLVED');
  PERFORM pg_temp.eq('d highest seen', (SELECT last_number FROM public.invoice_counters WHERE tenant_id = tb AND series = 'BILL:' || pre), 3::bigint);
  ok := ok || 'd: reused number refused BILL_NO_TAKEN, kept, nothing written; right number accepted, refusal settled'::text;

  -- ── e. offline accept-and-flag vs online refusal ─────────────────────────
  bill := jsonb_build_object('sale_id', kb || 'S4', 'device_id', dev, 'bill_no', pre || '/' || fy || '/4', 'billed_at', bat,
    'offline', false, 'lines', jsonb_build_array(jsonb_build_object('product_id', kb || 'P3', 'qty', 3, 'unit_price', 9)),
    'payments', jsonb_build_array(jsonb_build_object('method', 'CASH', 'amount', 27)));
  r := public.till_process_sale(bill);
  PERFORM pg_temp.eq('e1 online refused', r->>'code', 'NEGATIVE_STOCK_BLOCKED');
  r := public.till_process_sale(jsonb_set(bill, '{offline}', 'true'));
  PERFORM pg_temp.eq('e2 offline accepted', r->>'ok', 'true');
  PERFORM pg_temp.eq('e2 flag', r->'flags', '["STOCK_BELOW_ZERO"]'::jsonb);
  PERFORM pg_temp.eq('e2 short', (SELECT (detail->'lines'->0->>'short')::numeric FROM public.till_bill_exceptions
                                   WHERE tenant_id = tb AND ref_id = kb || 'S4' AND kind = 'STOCK_BELOW_ZERO'), 2::numeric);
  PERFORM pg_temp.eq('e2 balance clamps at 0 (process_sale, frozen)',
    (SELECT quantity::numeric FROM public.inventory_balances WHERE tenant_id = tb AND product_id = kb || 'P3'), 0::numeric);
  -- process_sale itself, as web calls it: still refuses, setting unset or naming another sale
  PERFORM pg_temp.as_user(ua);
  UPDATE public.inventory_balances SET quantity = 0 WHERE tenant_id = ta AND product_id = ka || 'P3';
  BEGIN
    PERFORM public.process_sale(p_id => ka || 'W1', p_items => jsonb_build_array(jsonb_build_object('id', ka || 'P3', 'quantity', 1, 'name', 'till three', 'rate', 9)),
      p_total_amount => 9, p_user_id => ua, p_tenant_id => ta);
    RAISE EXCEPTION 'FAIL e3: web sale below zero accepted';
  EXCEPTION WHEN OTHERS THEN IF SQLERRM NOT LIKE 'NEGATIVE_STOCK_BLOCKED%' THEN RAISE; END IF;
  END;
  PERFORM set_config('app.till_offline_accept', ka || 'OTHER', true);
  BEGIN
    PERFORM public.process_sale(p_id => ka || 'W1', p_items => jsonb_build_array(jsonb_build_object('id', ka || 'P3', 'quantity', 1, 'name', 'till three', 'rate', 9)),
      p_total_amount => 9, p_user_id => ua, p_tenant_id => ta);
    RAISE EXCEPTION 'FAIL e4: setting for another sale exempted this one';
  EXCEPTION WHEN OTHERS THEN IF SQLERRM NOT LIKE 'NEGATIVE_STOCK_BLOCKED%' THEN RAISE; END IF;
  END;
  PERFORM set_config('app.till_offline_accept', '', true);
  PERFORM pg_temp.as_user(ub);
  -- credit limit 500; customer owes 52.50 (S2); a 600 credit bill
  bill := jsonb_build_object('sale_id', kb || 'S5', 'device_id', dev, 'bill_no', pre || '/' || fy || '/5', 'billed_at', bat,
    'offline', false, 'customer_id', kb || 'C',
    'lines', jsonb_build_array(jsonb_build_object('product_id', kb || 'P2', 'qty', 1, 'unit_price', 600, 'gst_rate', 0)),
    'payments', jsonb_build_array(jsonb_build_object('method', 'CREDIT', 'amount', 600)));
  r := public.till_process_sale(bill);
  PERFORM pg_temp.eq('e5 online refused', r->>'code', 'CREDIT_LIMIT_EXCEEDED');
  r := public.till_process_sale(jsonb_set(bill, '{offline}', 'true'));
  PERFORM pg_temp.eq('e6 offline accepted', r->'flags', '["CREDIT_LIMIT_PASSED"]'::jsonb);
  PERFORM pg_temp.eq('e6 owes', (SELECT outstanding_balance FROM public.clients WHERE id = kb || 'C'), 652.50::numeric);
  ok := ok || 'e: online refused NEGATIVE_STOCK_BLOCKED / CREDIT_LIMIT_EXCEEDED; offline accepted + STOCK_BELOW_ZERO (short 2) / CREDIT_LIMIT_PASSED; web process_sale still refuses'::text;

  -- ── f. differing total, split tender, bad series/till, unpaid walk-in ────
  r := public.till_process_sale(jsonb_build_object('sale_id', kb || 'S6', 'device_id', dev, 'bill_no', pre || '/' || fy || '/6', 'billed_at', bat,
    'lines', jsonb_build_array(jsonb_build_object('product_id', kb || 'P1', 'qty', 1, 'unit_price', 30, 'gst_rate', 18)),
    'payments', jsonb_build_array(jsonb_build_object('method', 'CASH', 'amount', 10), jsonb_build_object('method', 'UPI', 'amount', 25.40)),
    'client_total', 35.41));
  PERFORM pg_temp.eq('f1 flags', r->'flags', '["TOTAL_DIFFERS", "TENDER_BOOKED_DIFFERENTLY"]'::jsonb);
  PERFORM pg_temp.eq('f1 server total booked', (SELECT "totalAmount" FROM public.sales WHERE id = kb || 'S6'), 35.40::numeric);
  PERFORM pg_temp.eq('f1 booked as largest', (SELECT "paymentMethod" FROM public.sales WHERE id = kb || 'S6'), 'UPI');
  PERFORM pg_temp.eq('f1 split kept', (SELECT payments FROM public.till_sales WHERE sale_id = kb || 'S6'),
    '[{"amount": 10, "method": "CASH"}, {"amount": 25.40, "method": "UPI"}]'::jsonb);
  r := public.till_process_sale(jsonb_build_object('sale_id', kb || 'S7', 'device_id', dev, 'bill_no', 'C9/' || fy || '/1', 'billed_at', bat,
    'lines', jsonb_build_array(jsonb_build_object('product_id', kb || 'P1', 'qty', 1, 'unit_price', 30))));
  PERFORM pg_temp.eq('f2 series', r->>'code', 'TILL_BILL_SERIES_MISMATCH');
  r := public.till_process_sale(jsonb_build_object('sale_id', kb || 'S8', 'device_id', gen_random_uuid(), 'bill_no', pre || '/' || fy || '/8', 'billed_at', bat,
    'lines', jsonb_build_array(jsonb_build_object('product_id', kb || 'P1', 'qty', 1, 'unit_price', 30))));
  PERFORM pg_temp.eq('f3 till', r->>'code', 'TILL_DEVICE_UNKNOWN');
  r := public.till_process_sale(jsonb_build_object('sale_id', kb || 'S9', 'device_id', dev, 'bill_no', pre || '/' || fy || '/9', 'billed_at', bat,
    'lines', jsonb_build_array(jsonb_build_object('product_id', kb || 'P1', 'qty', 1, 'unit_price', 30)), 'payments', '[]'::jsonb));
  PERFORM pg_temp.eq('f4 unpaid walk-in', r->>'code', 'TILL_UNPAID_NEEDS_CUSTOMER');
  r := public.till_process_sale(jsonb_build_object('sale_id', kb || 'S10', 'device_id', dev, 'bill_no', pre || '/' || fy || '/10', 'billed_at', bat,
    'lines', jsonb_build_array(jsonb_build_object('product_id', kx || 'P1', 'qty', 1, 'unit_price', 30))));
  PERFORM pg_temp.eq('f5 other shop''s product', r->>'code', 'TILL_PRODUCT_UNKNOWN');
  ok := ok || 'f: TOTAL_DIFFERS (server total booked), split tender booked as largest + flagged, series/till/walk-in/foreign product refused with codes'::text;

  -- ── g. void ──────────────────────────────────────────────────────────────
  v := (SELECT quantity::numeric FROM public.inventory_balances WHERE tenant_id = tb AND product_id = kb || 'P1');
  r := public.till_void_sale(kb || 'S6', 'test');
  PERFORM pg_temp.eq('g1 voided', r->>'duplicate', 'false');
  PERFORM pg_temp.eq('g1 stock back', (SELECT quantity::numeric FROM public.inventory_balances WHERE tenant_id = tb AND product_id = kb || 'P1'), v + 1);
  r := public.till_void_sale(kb || 'S6', 'test');
  PERFORM pg_temp.eq('g2 again', r->>'duplicate', 'true');
  r := public.till_void_sale(kb || 'NOPE1234', 'test');
  PERFORM pg_temp.eq('g3 unknown', r->>'code', 'TILL_SALE_UNKNOWN');
  PERFORM pg_temp.eq('g3 kept', (SELECT count(*) FROM public.till_bill_exceptions WHERE tenant_id = tb AND op = 'VOID' AND kind = 'REFUSED'), 1::bigint);
  ok := ok || 'g: void puts stock back, repeat -> duplicate, unknown bill refused and kept'::text;

  -- ── h. return against a till bill (S1: 7 x P1 @30) ───────────────────────
  v := (SELECT quantity::numeric FROM public.inventory_balances WHERE tenant_id = tb AND product_id = kb || 'P1');
  r := public.till_process_return(jsonb_build_object('return_id', kb || 'R1', 'sale_id', kb || 'S1', 'reason', 'test',
    'lines', jsonb_build_array(jsonb_build_object('product_id', kb || 'P1', 'qty', 2))));
  PERFORM pg_temp.eq('h1 ok', r->>'ok', 'true');
  PERFORM pg_temp.eq('h1 stock back', (SELECT quantity::numeric FROM public.inventory_balances WHERE tenant_id = tb AND product_id = kb || 'P1'), v + 2);
  PERFORM pg_temp.eq('h1 rate from the bill', (SELECT rate FROM public.sales_return_items WHERE return_id = kb || 'R1'), 30::numeric);
  -- process_sales_return's own rule for a GST-after-discount bill: the P1 line's
  -- share of the discount was 6.77, so 2 of 7 carry ROUND(2 x 6.77 / 7, 2) = 1.93;
  -- 60 - 1.93 = 58.07, + 18% GST 10.45 = 68.52
  PERFORM pg_temp.eq('h1 refund worked out by the server', (r->>'total_amount')::numeric, 68.52);
  r := public.till_process_return(jsonb_build_object('return_id', kb || 'R1', 'sale_id', kb || 'S1',
    'lines', jsonb_build_array(jsonb_build_object('product_id', kb || 'P1', 'qty', 2))));
  PERFORM pg_temp.eq('h2 again', r->>'duplicate', 'true');
  r := public.till_process_return(jsonb_build_object('return_id', kb || 'R2', 'sale_id', kb || 'S1',
    'lines', jsonb_build_array(jsonb_build_object('product_id', kb || 'P1', 'qty', 6))));
  PERFORM pg_temp.eq('h3 too many', r->>'code', 'TILL_RETURN_TOO_MANY');
  ok := ok || 'h: return from the bill''s own lines, stock back, refund 68.52 by the server, repeat -> duplicate, over-return refused'::text;

  -- ── i. who sees the exceptions ───────────────────────────────────────────
  r := public.till_exceptions_list('OPEN', 200);
  IF (r->>'open_count')::int < 5 OR (r->>'refused_open')::int < 4 THEN
    RAISE EXCEPTION 'FAIL i1: owner list %', r->>'open_count';
  END IF;
  r := public.till_exception_resolve((SELECT id FROM public.till_bill_exceptions WHERE tenant_id = tb AND ref_id = kb || 'S4' AND kind = 'STOCK_BELOW_ZERO'), 'counted the shelf');
  PERFORM pg_temp.eq('i2 resolved', r->>'duplicate', 'false');
  r := public.till_exception_resolve((SELECT id FROM public.till_bill_exceptions WHERE tenant_id = tb AND ref_id = kb || 'S4' AND kind = 'STOCK_BELOW_ZERO'), 'again');
  PERFORM pg_temp.eq('i2 again', r->>'duplicate', 'true');
  PERFORM pg_temp.as_user(sb);
  BEGIN
    r := public.till_exceptions_list('OPEN', 200);
    RAISE EXCEPTION 'FAIL i3: staff listed exceptions';
  EXCEPTION WHEN OTHERS THEN IF SQLERRM <> 'Access denied' THEN RAISE; END IF;
  END;
  EXECUTE 'SET LOCAL ROLE authenticated';
  n := (SELECT count(*) FROM public.till_bill_exceptions);
  EXECUTE 'RESET ROLE';
  PERFORM pg_temp.eq('i4 staff sees no rows through RLS', n, 0::bigint);
  PERFORM pg_temp.as_user((x->>'u')::uuid);
  EXECUTE 'SET LOCAL ROLE authenticated';
  n := (SELECT count(*) FROM public.till_bill_exceptions) + (SELECT count(*) FROM public.till_sales);
  EXECUTE 'RESET ROLE';
  PERFORM pg_temp.eq('i5 another shop''s owner sees none', n, 0::bigint);
  PERFORM pg_temp.eq('i5 list', (public.till_exceptions_list('ALL', 200)->>'open_count')::int, 0);
  PERFORM pg_temp.as_user(ub);
  EXECUTE 'SET LOCAL ROLE authenticated';
  n := (SELECT count(*) FROM public.till_bill_exceptions);
  BEGIN
    INSERT INTO public.till_bill_exceptions (tenant_id, op, ref_id, kind) VALUES (tb, 'SALE', 'x', 'REFUSED');
    RAISE EXCEPTION 'FAIL i6: owner wrote the table directly';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  EXECUTE 'RESET ROLE';
  IF n = 0 THEN RAISE EXCEPTION 'FAIL i6: owner sees no rows through RLS'; END IF;
  ok := ok || 'i: owner lists/resolves (idempotent); staff refused + no rows; other shop sees none; no direct writes'::text;

  -- ── j. signatures, grants, backups ───────────────────────────────────────
  IF EXISTS (SELECT 1 FROM pg_proc WHERE pronamespace = 'public'::regnamespace
              AND proname IN ('process_sale', 'till_process_sale', 'till_void_sale', 'till_process_return', 'till_bill_totals',
                              'till_exceptions_list', 'till_exception_resolve', 'till_can_review')
              GROUP BY proname HAVING count(*) > 1) THEN
    RAISE EXCEPTION 'FAIL j1: an overload exists';
  END IF;
  IF has_function_privilege('anon', 'public.till_process_sale(jsonb)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.till_void_sale(text,text)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.till_process_return(jsonb)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.till_exceptions_list(text,integer)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public._till_flag(uuid,text,text,text,uuid,text,text,text,text,jsonb,jsonb)', 'EXECUTE') THEN
    RAISE EXCEPTION 'FAIL j2: grants too wide';
  END IF;
  IF EXISTS (SELECT 1 FROM public.shop_backup_tables() WHERE table_name IN ('till_sales', 'till_bill_exceptions')) THEN
    RAISE EXCEPTION 'FAIL j3: till tables in shop backups';
  END IF;
  ok := ok || 'j: one signature each, anon cannot call, internals not granted, tables outside backups'::text;

  RAISE EXCEPTION 'ALL OK (rolled back, % checks): %', cardinality(ok), array_to_string(ok, ' || ');
END
$t$;
