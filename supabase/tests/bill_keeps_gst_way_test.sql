-- Returns follow the bill's own GST way (20270295). Side-effect-free: ends in RAISE EXCEPTION, so
-- it always rolls back ('ALL OK ...' or 'FAIL ...').
CREATE OR REPLACE FUNCTION pg_temp.eq(p_label text, p_got anyelement, p_want anyelement) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF p_got IS DISTINCT FROM p_want THEN RAISE EXCEPTION 'FAIL %: got %, want %', p_label, p_got, p_want; END IF; END $$;
CREATE TEMP TABLE shop (t uuid, u uuid, d uuid) ON COMMIT PRESERVE ROWS;
INSERT INTO shop VALUES (gen_random_uuid(), gen_random_uuid(), gen_random_uuid());
-- the setting, saved so long ago (its trigger would write now)
CREATE OR REPLACE FUNCTION pg_temp.way(p text, p_ago interval DEFAULT '30 days') RETURNS void LANGUAGE sql AS $$ UPDATE public.business_profile SET tax_mode = p, updated_at = now() - p_ago WHERE tenant_id = (SELECT t FROM shop) $$;
-- the goods' total as the web and the phone work it out; lines are [quantity, price, GST rate] for A, B, ...
CREATE OR REPLACE FUNCTION pg_temp.total(p_way text, p_lines numeric[], p_disc numeric) RETURNS numeric LANGUAGE sql AS $$
  SELECT (public.till_bill_totals((SELECT jsonb_agg(jsonb_build_object('qty', p_lines[i][1], 'unit_price', p_lines[i][2], 'gst_rate', p_lines[i][3]) ORDER BY i) FROM generate_subscripts(p_lines, 1) i), p_disc, p_way) ->> 'total')::numeric $$;
CREATE OR REPLACE FUNCTION pg_temp.items(p_lines numeric[]) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_agg(jsonb_build_object('id', 'BGW-' || chr(64 + i), 'name', chr(64 + i), 'quantity', p_lines[i][1], 'rate', p_lines[i][2], 'taxRate', p_lines[i][3]) ORDER BY i) FROM generate_subscripts(p_lines, 1) i WHERE p_lines[i][1] > 0 $$;
CREATE OR REPLACE FUNCTION pg_temp.sell(p_id text, p_way text, p_lines numeric[], p_disc numeric DEFAULT 0, p_charges numeric DEFAULT 0, p_delivery boolean DEFAULT false, p_at timestamptz DEFAULT NULL, p_date date DEFAULT NULL) RETURNS void LANGUAGE sql AS $$
  SELECT public.process_sale(p_id => p_id, p_shop_id => NULL, p_payment_method => 'CASH', p_payment_status => 'PAID', p_sold_at => p_at,
    p_date => COALESCE(p_date, (now() AT TIME ZONE 'Asia/Kolkata')::date)::text, p_user_id => (SELECT u FROM shop), p_tenant_id => (SELECT t FROM shop), p_discount => p_disc, p_gst_after_discount => p_way <> 'NONE',
    p_paid_amount => pg_temp.total(p_way, p_lines, p_disc) + p_charges, p_total_amount => pg_temp.total(p_way, p_lines, p_disc) + p_charges, p_items => pg_temp.items(p_lines));
  UPDATE public.sales SET delivery_method = 'DELIVERY' WHERE id = p_id AND p_delivery $$;
CREATE OR REPLACE FUNCTION pg_temp.back(p_id text, p_sale text, p_lines numeric[], p_sent numeric DEFAULT 1) RETURNS numeric LANGUAGE plpgsql AS $$
BEGIN
  PERFORM public.process_sales_return(p_id => p_id, p_tenant_id => (SELECT t FROM shop), p_sale_id => p_sale, p_invoice_id => NULL, p_client_id => NULL, p_client_name => 'x',
    p_items => pg_temp.items(p_lines), p_total_amount => p_sent, p_reason => 't', p_date => current_date, p_refund_method => 'CASH');
  RETURN (SELECT total_amount FROM public.sales_returns WHERE id = p_id);
END $$;
CREATE OR REPLACE FUNCTION pg_temp.kept(p_id text) RETURNS text LANGUAGE sql AS $$ SELECT to_jsonb(s) ->> 'gst_mode' FROM public.sales s WHERE id = p_id $$;
-- a bill from before the column
CREATE OR REPLACE FUNCTION pg_temp.forget(p_id text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF pg_temp.kept(p_id) IS NOT NULL THEN UPDATE public.sales SET gst_mode = NULL WHERE id = p_id; END IF; END $$;

DO $t$
DECLARE
  t uuid := (SELECT s.t FROM shop s); u uuid := (SELECT s.u FROM shop s); d uuid := (SELECT s.d FROM shop s); w uuid := gen_random_uuid();
  a text; b text; k int := 0; s text; r jsonb; v numeric; total numeric; lines numeric[]; disc numeric; got numeric; lower int := 0; before jsonb;
  at text := to_char(now() - interval '1 hour', 'YYYY-MM-DD"T"HH24:MI:SSOF');
  fy text := right(public.current_indian_fy(((now() - interval '1 hour') AT TIME ZONE 'Asia/Kolkata')::date), 5);
BEGIN
  ALTER TABLE public.business_profile DISABLE TRIGGER trg_set_updated_at;
  INSERT INTO public.tenants (id, name, plan, status) VALUES (t, 'GST way', 'PRO', 'ACTIVE');
  INSERT INTO public.gl_accounts (tenant_id, code, name, type, category, normal_balance)
  SELECT t, c, c, y, y, n FROM (VALUES ('1000', 'ASSET', 'DEBIT'), ('1100', 'ASSET', 'DEBIT'), ('1200', 'ASSET', 'DEBIT'), ('1300', 'ASSET', 'DEBIT'), ('2000', 'LIABILITY', 'CREDIT'),
    ('2200', 'LIABILITY', 'CREDIT'), ('4000', 'REVENUE', 'CREDIT'), ('5000', 'EXPENSE', 'DEBIT')) x(c, y, n) WHERE NOT EXISTS (SELECT 1 FROM public.gl_accounts WHERE tenant_id = t);
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (u::text, 'owner', t, ARRAY['OWNER']);
  INSERT INTO public.business_profile (id, tenant_id, tax_mode) VALUES ('BGW-BP', t, 'NONE');
  INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance, is_default) VALUES ('BGW-CASH', t, 'Cash', 'CASH', 0, true), ('BGW-UPI', t, 'UPI', 'UPI', 0, false);
  INSERT INTO public.inventory_locations (id, tenant_id, name, type) VALUES (w, t, 'W', 'WAREHOUSE');
  INSERT INTO public.products (id, tenant_id, name, "costPrice", "sellingPrice") SELECT 'BGW-' || c, t, c, 5, 10 FROM unnest(ARRAY['A', 'B', 'C']) c;
  INSERT INTO public.inventory_balances (location_id, product_id, quantity, tenant_id) SELECT w, 'BGW-' || c, 1000000, t FROM unnest(ARRAY['A', 'B', 'C']) c;
  PERFORM set_config('request.jwt.claims', jsonb_build_object('sub', u, 'role', 'authenticated')::text, true), set_config('request.jwt.claim.sub', u::text, true);
  PERFORM public.till_register(d, 'Till 1');

  -- 1. sold in one way, returned after the setting was changed to another, in every pair: a part and then the
  --    rest give back what was paid; the same for a bill from before the column, where the total proves the way
  FOREACH a IN ARRAY ARRAY['EXCLUSIVE', 'INCLUSIVE', 'NONE'] LOOP
    FOREACH b IN ARRAY ARRAY['EXCLUSIVE', 'INCLUSIVE', 'NONE'] LOOP
      FOREACH disc IN ARRAY ARRAY[0, 50] LOOP
        FOREACH s IN ARRAY ARRAY['new', 'old'] LOOP
          k := k + 1; PERFORM pg_temp.way(a);
          PERFORM pg_temp.sell('BGW-S' || k, a, ARRAY[[5, 100, 18], [1, 250, 5]], disc);
          IF s = 'old' THEN PERFORM pg_temp.forget('BGW-S' || k); END IF;
          PERFORM pg_temp.way(b);
          total := pg_temp.total(a, ARRAY[[5, 100, 18], [1, 250, 5]], disc);
          IF s = 'old' AND a = 'NONE' AND b <> 'NONE' THEN
            -- not proved by the total (GST inside looks the same): as today, the figure sent
            PERFORM pg_temp.eq('1 old bill without GST: as today', pg_temp.back('BGW-R' || k || 'a', 'BGW-S' || k, ARRAY[[2, 100, 18]], 200), 200.00);
            CONTINUE;
          END IF;
          got := pg_temp.back('BGW-R' || k || 'a', 'BGW-S' || k, ARRAY[[2, 100, 18]], 200);
          v := 200 - 200 * disc / 750; IF a = 'EXCLUSIVE' THEN v := v * 1.18; END IF;
          PERFORM pg_temp.eq(format('1 %s sold %s, now %s, discount %s: a part within 2 paise (%s, %s)', s, a, b, disc, got, v), abs(got - v) <= 0.02, true);
          got := got + pg_temp.back('BGW-R' || k || 'b', 'BGW-S' || k, ARRAY[[3, 100, 18], [1, 250, 5]], 550);
          PERFORM pg_temp.eq(format('1 %s sold %s, now %s, discount %s: all of it', s, a, b, disc), got, total);
        END LOOP;
      END LOOP;
    END LOOP;
  END LOOP;

  FOREACH a IN ARRAY ARRAY['EXCLUSIVE', 'INCLUSIVE', 'NONE'] LOOP
    PERFORM pg_temp.way(a); PERFORM pg_temp.sell('BGW-K' || a, a, ARRAY[[1, 100, 18]]);
    PERFORM pg_temp.eq('1 kept on the bill', pg_temp.kept('BGW-K' || a), a);
  END LOOP;

  -- 2. one by one, prices that do not divide: the parts add up to the bill to the paisa, never below 0
  FOREACH a IN ARRAY ARRAY['EXCLUSIVE', 'INCLUSIVE', 'NONE'] LOOP
    PERFORM pg_temp.way(a);
    FOR i IN 1..12 LOOP
      lines := ARRAY[[3, 33.33 + i * 1.07, 18], [2, 7.77 + i * 0.31, 5], [1, 101.01 + i, 12]]; disc := i * 1.37; got := 0;
      PERFORM pg_temp.sell(format('BGW-O%s%s', a, i), a, lines, disc);
      FOR j IN 1..6 LOOP
        v := pg_temp.back(format('BGW-OR%s%s-%s', a, i, j), format('BGW-O%s%s', a, i), CASE WHEN j <= 3 THEN ARRAY[[1, lines[1][2], 18]] WHEN j <= 5 THEN ARRAY[[0, 0, 0], [1, lines[2][2], 5]] ELSE ARRAY[[0, 0, 0], [0, 0, 0], [1, lines[3][2], 12]] END);
        IF v < 0 THEN RAISE EXCEPTION 'FAIL 2 below 0'; END IF;
        got := got + v;
      END LOOP;
      PERFORM pg_temp.eq(format('2 %s %s: the parts are the bill', a, i), got, pg_temp.total(a, lines, disc));
    END LOOP;
  END LOOP;

  -- 3. charges stay out, and do not make the way look another one
  PERFORM pg_temp.way('INCLUSIVE');
  PERFORM pg_temp.sell('BGW-D1', 'INCLUSIVE', ARRAY[[1, 1000, 5]], 0, 50, true);   -- a delivery fee as large as the GST on top would be
  PERFORM pg_temp.forget('BGW-D1');
  PERFORM pg_temp.eq('3 fee like GST: not proved, as today', pg_temp.back('BGW-DR1', 'BGW-D1', ARRAY[[1, 1000, 5]]), 1000.00);
  PERFORM pg_temp.sell('BGW-D4', 'INCLUSIVE', ARRAY[[1, 1000, 18]], 0, 40, true); PERFORM pg_temp.forget('BGW-D4'); PERFORM pg_temp.way('EXCLUSIVE');
  PERFORM pg_temp.eq('3 fee smaller than the GST: proved', pg_temp.back('BGW-DR4', 'BGW-D4', ARRAY[[1, 1000, 18]]), 1000.00); PERFORM pg_temp.way('INCLUSIVE');
  PERFORM pg_temp.sell('BGW-D2', 'INCLUSIVE', ARRAY[[1, 1000, 18]], 100, 40, true);
  PERFORM pg_temp.way('EXCLUSIVE');
  PERFORM pg_temp.eq('3 fee kept out', pg_temp.back('BGW-DR2', 'BGW-D2', ARRAY[[1, 1000, 18]]), 900.00);
  PERFORM pg_temp.sell('BGW-D3', 'EXCLUSIVE', ARRAY[[1, 1000, 18]], 100, 40, true);
  PERFORM pg_temp.way('NONE');
  PERFORM pg_temp.eq('3 fee kept out, GST on top', pg_temp.back('BGW-DR3', 'BGW-D3', ARRAY[[1, 1000, 18]]), 1062.00);

  -- 4. a bill made before the change and sent after it (offline): not known, so the total decides
  PERFORM pg_temp.way('EXCLUSIVE', '1 hour'); PERFORM pg_temp.sell('BGW-L1', 'INCLUSIVE', ARRAY[[1, 118, 18]], p_at => now() - interval '2 hours');
  PERFORM pg_temp.eq('4 inside, arrived under on top: not known', pg_temp.kept('BGW-L1'), NULL::text);
  PERFORM pg_temp.eq('4 inside, arrived under on top', pg_temp.back('BGW-LR1', 'BGW-L1', ARRAY[[1, 118, 18]]), 118.00);
  PERFORM pg_temp.way('NONE'); PERFORM pg_temp.sell('BGW-L2', 'EXCLUSIVE', ARRAY[[1, 100, 18]]);
  PERFORM pg_temp.eq('4 on top, arrived under none: not known', pg_temp.kept('BGW-L2'), NULL::text);
  PERFORM pg_temp.eq('4 on top, arrived under none', pg_temp.back('BGW-LR2', 'BGW-L2', ARRAY[[1, 100, 18]]), 118.00);

  PERFORM pg_temp.sell('BGW-L3', 'INCLUSIVE', ARRAY[[1, 118, 18]], p_date => current_date - 3);
  PERFORM pg_temp.eq('4 no time, but an earlier day', pg_temp.kept('BGW-L3'), NULL::text);
  PERFORM pg_temp.way('EXCLUSIVE', '2 hours'); PERFORM pg_temp.sell('BGW-L4', 'EXCLUSIVE', ARRAY[[1, 100, 18]], p_at => now() - interval '1 hour');
  PERFORM pg_temp.eq('4 made after the change', pg_temp.kept('BGW-L4'), 'EXCLUSIVE');

  -- 4b. a way kept on the bill is never overruled, however odd the total; and not kept, an odd total proves nothing
  PERFORM pg_temp.way('EXCLUSIVE');
  PERFORM pg_temp.sell('BGW-Q1', 'EXCLUSIVE', ARRAY[[2, 100, 18]], 0, -5);
  PERFORM pg_temp.eq('4b kept, odd total', pg_temp.back('BGW-QR1', 'BGW-Q1', ARRAY[[1, 100, 18]]), 118.00);
  PERFORM pg_temp.sell('BGW-Q2', 'EXCLUSIVE', ARRAY[[2, 100, 18]], 0, -5); PERFORM pg_temp.forget('BGW-Q2');
  PERFORM pg_temp.eq('4b not kept, odd total: as today', pg_temp.back('BGW-QR2', 'BGW-Q2', ARRAY[[1, 100, 18]]), 118.00);
  -- 4c. a device that did not know of the change yet, sold after it: the total shows the old way, so none is kept
  FOREACH a IN ARRAY ARRAY['EXCLUSIVE', 'INCLUSIVE'] LOOP
    b := CASE a WHEN 'EXCLUSIVE' THEN 'INCLUSIVE' ELSE 'EXCLUSIVE' END;
    FOREACH disc IN ARRAY ARRAY[0, 13.37] LOOP
      k := k + 1; PERFORM pg_temp.way(b); total := pg_temp.total(a, ARRAY[[3, 33.33, 18], [2, 7.77, 5]], disc);
      PERFORM pg_temp.sell('BGW-Y' || k, a, ARRAY[[3, 33.33, 18], [2, 7.77, 5]], disc);
      PERFORM pg_temp.eq(format('4c sold %s, setting %s: not kept', a, b), pg_temp.kept('BGW-Y' || k), NULL::text);
      PERFORM pg_temp.eq(format('4c sold %s, setting %s: gives back what was paid', a, b), pg_temp.back('BGW-YR' || k, 'BGW-Y' || k, ARRAY[[3, 33.33, 18], [2, 7.77, 5]]), total);
    END LOOP;
  END LOOP;
  PERFORM pg_temp.way('EXCLUSIVE');
  PERFORM pg_temp.sell('BGW-Q6', 'EXCLUSIVE', ARRAY[[1, 1000, 18]], 100, 40, true);
  PERFORM pg_temp.eq('4c a fee on top is no contradiction', pg_temp.kept('BGW-Q6'), 'EXCLUSIVE');
  -- goods without GST: every way is the same money
  PERFORM pg_temp.sell('BGW-Q4', 'EXCLUSIVE', ARRAY[[2, 100, 0]], 10); PERFORM pg_temp.forget('BGW-Q4'); PERFORM pg_temp.way('INCLUSIVE');
  PERFORM pg_temp.eq('4b 0 percent', pg_temp.back('BGW-QR4', 'BGW-Q4', ARRAY[[1, 100, 0]]), 95.00);

  -- 5. the bill edited after the change is made in the new way; a payment, a void and an unvoid change nothing
  PERFORM pg_temp.way('INCLUSIVE'); PERFORM pg_temp.sell('BGW-E1', 'INCLUSIVE', ARRAY[[1, 118, 18]]);
  PERFORM pg_temp.way('EXCLUSIVE');
  UPDATE public.sales SET "paidAmount" = 100, note = 'x' WHERE id = 'BGW-E1';
  PERFORM pg_temp.eq('5 another change', pg_temp.kept('BGW-E1'), 'INCLUSIVE');
  UPDATE public.sales SET voided_at = now() WHERE id = 'BGW-E1'; UPDATE public.sales SET voided_at = NULL WHERE id = 'BGW-E1';
  PERFORM pg_temp.eq('5 void and unvoid', pg_temp.kept('BGW-E1'), 'INCLUSIVE');
  PERFORM public.edit_sale(p_id => 'BGW-E1', p_items => pg_temp.items(ARRAY[[2, 100, 18]]), p_total_amount => 236, p_payment_method => 'CASH', p_payment_status => 'PAID', p_paid_amount => 236,
    p_date => current_date::text, p_shop_id => NULL, p_user_id => u, p_tenant_id => t, p_gst_after_discount => true, p_discount => 0);
  PERFORM pg_temp.eq('5 edited', pg_temp.kept('BGW-E1'), 'EXCLUSIVE');
  PERFORM pg_temp.way('NONE');
  PERFORM pg_temp.eq('5 edited, returned', pg_temp.back('BGW-ER1', 'BGW-E1', ARRAY[[2, 100, 18]]), 236.00);

  -- 6. a restore: the trigger stands aside, the row stays as the backup has it
  PERFORM pg_temp.way('INCLUSIVE');
  PERFORM set_config('app.restoring', 'on', true);
  INSERT INTO public.sales (id, tenant_id, items, "totalAmount", date, gst_after_discount) VALUES ('BGW-X1', t, '[]', 1, current_date::text, true);
  INSERT INTO public.sales (id, tenant_id, items, "totalAmount", date, gst_after_discount, gst_mode) VALUES ('BGW-X2', t, '[]', 1, current_date::text, true, 'EXCLUSIVE');
  UPDATE public.sales SET "totalAmount" = 2 WHERE id = 'BGW-X2';
  PERFORM pg_temp.eq('6 as in the backup', ARRAY[pg_temp.kept('BGW-X1'), pg_temp.kept('BGW-X2')], ARRAY[NULL, 'EXCLUSIVE']);
  PERFORM set_config('app.restoring', '', true);

  -- 7. does not close when the lines do not explain the total, or something is still out
  PERFORM pg_temp.way('INCLUSIVE'); PERFORM pg_temp.sell('BGW-Z1', 'INCLUSIVE', ARRAY[[2, 100, 18]], 0, -20);
  PERFORM pg_temp.eq('7 total below the goods: as before', pg_temp.back('BGW-ZR1', 'BGW-Z1', ARRAY[[1, 100, 18]]), 100.00);
  -- an undone return is not counted
  PERFORM pg_temp.sell('BGW-Z2', 'INCLUSIVE', ARRAY[[2, 100, 18]], 0);
  PERFORM pg_temp.back('BGW-ZR2', 'BGW-Z2', ARRAY[[1, 100, 18]]);
  DELETE FROM public.client_refunds WHERE return_id = 'BGW-ZR2'; UPDATE public.client_refunds SET deleted_at = now() WHERE return_id = 'BGW-ZR2';
  PERFORM public.reverse_sales_return('BGW-ZR2', t);
  PERFORM pg_temp.eq('7 after an undone return', pg_temp.back('BGW-ZR3', 'BGW-Z2', ARRAY[[2, 100, 18]]), 200.00);

  -- 7b. only roundings are settled by the last return: a price rounded up by the form is, another price is not
  PERFORM pg_temp.way('NONE');
  PERFORM pg_temp.sell('BGW-F4', 'NONE', ARRAY[[100, 10.005, 0]], 100);
  PERFORM pg_temp.eq('7b price rounded by the form', pg_temp.back('BGW-FR4', 'BGW-F4', ARRAY[[100, 10.01, 0]]), 900.50);
  PERFORM pg_temp.sell('BGW-F5', 'NONE', ARRAY[[2, 100, 0]]);
  PERFORM pg_temp.eq('7b another price', pg_temp.back('BGW-FR5', 'BGW-F5', ARRAY[[2, 90, 0]], 180), 180.00);

  -- 7c. no bill: as before
  FOREACH a IN ARRAY ARRAY['EXCLUSIVE', 'INCLUSIVE', 'NONE'] LOOP
    PERFORM pg_temp.way(a);
    PERFORM pg_temp.eq('7c no bill ' || a, pg_temp.back('BGW-GR' || a, NULL, ARRAY[[1, 100, 18]], 100), 100.00);
  END LOOP;

  -- 8. the till: a return after the change books the bill's way too
  PERFORM pg_temp.way('EXCLUSIVE');
  r := public.till_process_sale(jsonb_build_object('sale_id', 'BGW-T000001', 'device_id', d, 'bill_no', 'C1/' || fy || '/1', 'billed_at', at, 'bill_discount', 0,
    'lines', jsonb_build_array(jsonb_build_object('product_id', 'BGW-A', 'qty', 2, 'unit_price', 100, 'gst_rate', 18)), 'payments', jsonb_build_array(jsonb_build_object('method', 'CASH', 'amount', 236))));
  PERFORM pg_temp.eq('8 till bill ' || r::text, r ->> 'ok', 'true');
  PERFORM pg_temp.eq('8 kept', pg_temp.kept('BGW-T000001'), 'EXCLUSIVE');
  PERFORM pg_temp.way('INCLUSIVE');
  r := public.till_process_return(jsonb_build_object('return_id', 'BGW-T000001-R1', 'sale_id', 'BGW-T000001', 'client_total', 118, 'lines', jsonb_build_array(jsonb_build_object('product_id', 'BGW-A', 'qty', 1))));
  PERFORM pg_temp.eq('8 till return ' || r::text, (r ->> 'total_amount')::numeric, 118.00);

  -- 9. "Pay back now" with the screen's own figure: the last part return of a bill goes through, a paisa or two
  --    over or under, and never pays more than is booked; a figure that is no rounding is refused as before
  INSERT INTO public.clients (id, tenant_id, name) VALUES ('BGW-C', t, 'Named');
  FOREACH a IN ARRAY ARRAY['EXCLUSIVE', 'INCLUSIVE', 'NONE'] LOOP
    PERFORM pg_temp.way(a);
    FOR i IN 1..12 LOOP
      lines := ARRAY[[3, 33.33 + i * 1.07, 18]]; disc := i * 1.37; s := format('BGW-P%s%s', a, i);
      total := pg_temp.total(a, lines, disc);
      PERFORM public.process_sale(p_id => s, p_shop_id => 'BGW-C', p_payment_method => 'CASH', p_payment_status => 'PAID', p_date => current_date::text, p_user_id => u, p_tenant_id => t,
        p_discount => disc, p_gst_after_discount => a <> 'NONE', p_paid_amount => total, p_total_amount => total, p_items => pg_temp.items(lines));
      -- each part as the screens work it out: the unit's share of the discount, and its GST
      v := ROUND(lines[1][2] - disc / 3, 2); IF a = 'EXCLUSIVE' THEN v := v + ROUND((lines[1][2] - disc / 3) * 0.18, 2); END IF;
      FOR j IN 1..3 LOOP
        PERFORM public.process_sales_return(p_id => s || '-' || j, p_tenant_id => t, p_sale_id => s, p_invoice_id => NULL, p_client_id => 'BGW-C', p_client_name => 'Named',
          p_items => pg_temp.items(ARRAY[[1, lines[1][2], 18]]), p_total_amount => v, p_reason => 't', p_date => current_date,
          p_refund_amount => v, p_refund_method => 'CASH');
        SELECT x.total_amount INTO got FROM public.sales_returns x WHERE x.id = s || '-' || j;
        IF (SELECT sum(f.amount) FROM public.client_refunds f WHERE f.return_id = s || '-' || j AND f.deleted_at IS NULL) > got THEN RAISE EXCEPTION 'FAIL 9 paid more than booked'; END IF;
        IF got < v THEN lower := lower + 1; END IF;
      END LOOP;
      PERFORM pg_temp.eq('9 the parts are the bill ' || s, (SELECT sum(x.total_amount) FROM public.sales_returns x WHERE x.sale_id = s), total);
    END LOOP;
  END LOOP;
  IF lower < 5 THEN RAISE EXCEPTION 'FAIL 9 only % returns closed lower than the screen: proves too little', lower; END IF;
  BEGIN
    PERFORM public.process_sale(p_id => 'BGW-PX', p_shop_id => 'BGW-C', p_payment_method => 'CASH', p_payment_status => 'PAID', p_date => current_date::text, p_user_id => u, p_tenant_id => t,
      p_discount => 0, p_gst_after_discount => false, p_paid_amount => 100, p_total_amount => 100, p_items => pg_temp.items(ARRAY[[1, 100, 0]]));
    PERFORM public.process_sales_return(p_id => 'BGW-PX-1', p_tenant_id => t, p_sale_id => 'BGW-PX', p_invoice_id => NULL, p_client_id => 'BGW-C', p_client_name => 'Named',
      p_items => pg_temp.items(ARRAY[[1, 100, 0]]), p_total_amount => 100, p_reason => 't', p_date => current_date, p_refund_amount => 100.50, p_refund_method => 'CASH');
    RAISE EXCEPTION 'FAIL 9 more than the return was paid out';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT LIKE 'Only % of this return can still be paid back%' THEN RAISE; END IF;
  END;
  RAISE EXCEPTION 'ALL OK 9 parts';
END $t$;
