-- Returns of discounted bills (20270294). Side-effect-free: ends in RAISE EXCEPTION, so it
-- always rolls back ('ALL OK ...' or 'FAIL ...'). psql variable "with": 1 = after the migration.
CREATE OR REPLACE FUNCTION pg_temp.eq(p_label text, p_got anyelement, p_want anyelement) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF p_got IS DISTINCT FROM p_want THEN RAISE EXCEPTION 'FAIL %: got %, want %', p_label, p_got, p_want; END IF; END $$;
CREATE TEMP TABLE shop (t uuid, u uuid, d uuid) ON COMMIT PRESERVE ROWS;
INSERT INTO shop VALUES (gen_random_uuid(), gen_random_uuid(), gen_random_uuid());
-- a bill as the web saves it: [quantity, price] for products A, B, ...; charges = delivery and service
CREATE OR REPLACE FUNCTION pg_temp.sell(p_id text, p_lines numeric[], p_disc numeric, p_client text DEFAULT NULL, p_charges numeric DEFAULT 0, p_flag boolean DEFAULT false, p_total numeric DEFAULT NULL) RETURNS void LANGUAGE sql AS $$
  SELECT public.process_sale(p_id => p_id, p_shop_id => p_client, p_payment_method => 'CASH', p_payment_status => 'PAID', p_date => current_date::text,
    p_user_id => (SELECT u FROM shop), p_tenant_id => (SELECT t FROM shop), p_discount => p_disc, p_gst_after_discount => p_flag,
    p_paid_amount => COALESCE(p_total, x.goods - p_disc + p_charges), p_total_amount => COALESCE(p_total, x.goods - p_disc + p_charges), p_items => x.items)
  FROM (SELECT sum(p_lines[i][1] * p_lines[i][2]) AS goods, jsonb_agg(jsonb_build_object('id', 'NGR-' || chr(64 + i), 'name', chr(64 + i), 'quantity', p_lines[i][1], 'rate', p_lines[i][2], 'taxRate', 18) ORDER BY i) AS items
          FROM generate_subscripts(p_lines, 1) i) x $$;
-- a return as a client sends it; sent = the total it worked out. Answers what was booked.
CREATE OR REPLACE FUNCTION pg_temp.back(p_id text, p_sale text, p_lines numeric[], p_sent numeric, p_client text DEFAULT NULL, p_amount numeric DEFAULT NULL, p_method text DEFAULT NULL) RETURNS numeric LANGUAGE plpgsql AS $$
BEGIN
  PERFORM public.process_sales_return(p_id => p_id, p_tenant_id => (SELECT t FROM shop), p_sale_id => p_sale, p_invoice_id => NULL, p_client_id => p_client, p_client_name => 'x',
    p_items => (SELECT jsonb_agg(jsonb_build_object('id', 'NGR-' || chr(64 + i), 'name', chr(64 + i), 'quantity', p_lines[i][1], 'rate', p_lines[i][2], 'taxRate', 18) ORDER BY i) FROM generate_subscripts(p_lines, 1) i WHERE p_lines[i][1] > 0),
    p_total_amount => p_sent, p_reason => 't', p_date => current_date, p_refund_amount => p_amount, p_refund_method => p_method);
  RETURN (SELECT total_amount FROM public.sales_returns WHERE id = p_id);
END $$;
CREATE OR REPLACE FUNCTION pg_temp.paid_back(p_id text) RETURNS text LANGUAGE sql AS $$ SELECT method || ' ' || trim_scale(amount) FROM public.client_refunds WHERE return_id = p_id AND deleted_at IS NULL $$;
SELECT set_config('ngr.with', :'with', false) \g /dev/null

DO $t$
DECLARE
  t uuid := (SELECT s.t FROM shop s); u uuid := (SELECT s.u FROM shop s); d uuid := (SELECT s.d FROM shop s); w uuid := gen_random_uuid();
  on_ boolean := current_setting('ngr.with') = '1'; r jsonb; hint text; m text; v numeric; q numeric;
  at text := to_char(now() - interval '1 hour', 'YYYY-MM-DD"T"HH24:MI:SSOF');
  fy text := right(public.current_indian_fy(((now() - interval '1 hour') AT TIME ZONE 'Asia/Kolkata')::date), 5);
BEGIN
  INSERT INTO public.tenants (id, name, plan, status) VALUES (t, 'No GST', 'PRO', 'ACTIVE');
  INSERT INTO public.gl_accounts (tenant_id, code, name, type, category, normal_balance)
  SELECT t, c, c, y, y, b FROM (VALUES ('1000', 'ASSET', 'DEBIT'), ('1100', 'ASSET', 'DEBIT'), ('1200', 'ASSET', 'DEBIT'), ('1300', 'ASSET', 'DEBIT'), ('2000', 'LIABILITY', 'CREDIT'),
    ('2200', 'LIABILITY', 'CREDIT'), ('4000', 'REVENUE', 'CREDIT'), ('5000', 'EXPENSE', 'DEBIT')) a(c, y, b) WHERE NOT EXISTS (SELECT 1 FROM public.gl_accounts WHERE tenant_id = t);
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (u::text, 'owner', t, ARRAY['OWNER']);
  INSERT INTO public.business_profile (id, tenant_id, tax_mode) VALUES ('NGR-BP', t, 'NONE');
  INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance, is_default) VALUES ('NGR-CASH', t, 'Cash', 'CASH', 0, true), ('NGR-UPI', t, 'UPI', 'UPI', 0, false);
  INSERT INTO public.inventory_locations (id, tenant_id, name, type) VALUES (w, t, 'W', 'WAREHOUSE');
  INSERT INTO public.products (id, tenant_id, name, "costPrice", "sellingPrice") SELECT 'NGR-' || c, t, c, 5, 10 FROM unnest(ARRAY['A', 'B', 'C']) c;
  INSERT INTO public.inventory_balances (location_id, product_id, quantity, tenant_id) SELECT w, 'NGR-' || c, 100000, t FROM unnest(ARRAY['A', 'B', 'C']) c;
  INSERT INTO public.clients (id, tenant_id, name) VALUES ('NGR-C', t, 'one');
  PERFORM set_config('request.jwt.claims', jsonb_build_object('sub', u, 'role', 'authenticated')::text, true), set_config('request.jwt.claim.sub', u::text, true);
  PERFORM public.till_register(d, 'Till 1');

  -- 1. all of it back, the client sends the old figure
  PERFORM pg_temp.sell('NGR-S1', ARRAY[[10, 100]], 100);
  PERFORM pg_temp.eq('1 whole return', pg_temp.back('NGR-R1', 'NGR-S1', ARRAY[[10, 100]], 1000, NULL, NULL, 'CASH'), 900.00);
  PERFORM pg_temp.eq('1 cash back', pg_temp.paid_back('NGR-R1'), 'CASH 900');
  PERFORM pg_temp.eq('1 a resend books nothing', pg_temp.back('NGR-R1', 'NGR-S1', ARRAY[[10, 100]], 1000, NULL, NULL, 'CASH'), 900.00);
  PERFORM pg_temp.eq('1 one refund', (SELECT count(*) FROM public.client_refunds WHERE return_id = 'NGR-R1'), 1::bigint);

  -- 2. in parts, over two products: 3 x 100 + 1 x 200, discount 50 = 450 paid
  PERFORM pg_temp.sell('NGR-S2', ARRAY[[3, 100], [1, 200]], 50);
  PERFORM pg_temp.eq('2 first part', pg_temp.back('NGR-R2a', 'NGR-S2', ARRAY[[1, 100]], 100), 90.00);
  PERFORM pg_temp.eq('2 after an earlier return', pg_temp.back('NGR-R2b', 'NGR-S2', ARRAY[[2, 100], [1, 200]], 400), 360.00);

  -- 3. a discount in percent is saved as money: 12.5% of 333.33 = 41.67
  PERFORM pg_temp.sell('NGR-S3', ARRAY[[1, 333.33]], ROUND(333.33 * 12.5 / 100, 2));
  PERFORM pg_temp.eq('3 percent', pg_temp.back('NGR-R3', 'NGR-S3', ARRAY[[1, 333.33]], 333.33), 291.66);

  -- 4. delivery and service charges of 75 are not paid back; a discount over the goods leaves 0
  PERFORM pg_temp.sell('NGR-S4', ARRAY[[10, 100]], 100, NULL, 75);
  PERFORM pg_temp.eq('4 charges', pg_temp.back('NGR-R4', 'NGR-S4', ARRAY[[10, 100]], 1000), 900.00);
  PERFORM pg_temp.sell('NGR-S5', ARRAY[[1, 100]], 120, NULL, 50);
  PERFORM pg_temp.eq('4 discount over the goods', pg_temp.back('NGR-R5', 'NGR-S5', ARRAY[[1, 100]], 100), 0.00);
  PERFORM pg_temp.eq('4 nothing paid back', pg_temp.paid_back('NGR-R5'), NULL::text);

  -- 5. a named customer: kept as credit; money back over the value is refused with the figure, and nothing is written
  PERFORM pg_temp.sell('NGR-S6', ARRAY[[10, 100]], 100, 'NGR-C');
  PERFORM pg_temp.eq('5 credit', pg_temp.back('NGR-R6', 'NGR-S6', ARRAY[[5, 100]], 500, 'NGR-C'), 450.00);
  PERFORM pg_temp.eq('5 balance', trim_scale(public._client_balance(t, 'NGR-C')), -450::numeric);
  BEGIN
    PERFORM pg_temp.back('NGR-R7', 'NGR-S6', ARRAY[[5, 100]], 500, 'NGR-C', 500, 'CASH');
    RAISE EXCEPTION 'FAIL 5 over the value was taken';
  EXCEPTION WHEN raise_exception THEN
    GET STACKED DIAGNOSTICS hint = PG_EXCEPTION_HINT, m = MESSAGE_TEXT;
    PERFORM pg_temp.eq('5 refusal ' || m, hint, 'REFUND_OVER_RETURN');
    PERFORM pg_temp.eq('5 says the figure', m LIKE '%450%', true);
  END;
  PERFORM pg_temp.eq('5 nothing written', (SELECT count(*) FROM public.sales_returns WHERE id = 'NGR-R7'), 0::bigint);
  PERFORM pg_temp.eq('5 the right amount', pg_temp.back('NGR-R7', 'NGR-S6', ARRAY[[5, 100]], 450, 'NGR-C', 450, 'CASH'), 450.00);

  -- 6. the till: its own figure is the server's, so nothing is flagged
  r := public.till_process_sale(jsonb_build_object('sale_id', 'NGR-T000001', 'device_id', d, 'bill_no', 'C1/' || fy || '/1', 'billed_at', at, 'bill_discount', 33.33,
    'lines', jsonb_build_array(jsonb_build_object('product_id', 'NGR-A', 'qty', 3, 'unit_price', 33.35), jsonb_build_object('product_id', 'NGR-B', 'qty', 1.5, 'unit_price', 101.01)),
    'payments', jsonb_build_array(jsonb_build_object('method', 'CASH', 'amount', 218.24))));
  PERFORM pg_temp.eq('6 till bill ' || r::text, r ->> 'ok', 'true');
  v := ROUND(33.35 - 33.33 * 33.35 / (3 * 33.35 + 1.5 * 101.01), 2);
  r := public.till_process_return(jsonb_build_object('return_id', 'NGR-T000001-R1', 'sale_id', 'NGR-T000001', 'client_total', v, 'lines', jsonb_build_array(jsonb_build_object('product_id', 'NGR-A', 'qty', 1))));
  PERFORM pg_temp.eq('6 till return ' || r::text, (r ->> 'total_amount')::numeric, v);
  PERFORM pg_temp.eq('6 not flagged', (SELECT count(*) FROM public.till_bill_exceptions WHERE tenant_id = t), 0::bigint);

  -- 7. as before: no discount; no bill; lines without prices; GST on top and inside, by the bill's rule and before it
  PERFORM pg_temp.sell('NGR-S8', ARRAY[[2, 100]], 0);
  PERFORM pg_temp.eq('7 no discount', pg_temp.back('NGR-R8', 'NGR-S8', ARRAY[[1, 100]], 100), 100.00);
  PERFORM pg_temp.eq('7 no bill', pg_temp.back('NGR-R9', NULL, ARRAY[[1, 100]], 77), 77.00);
  PERFORM pg_temp.sell('NGR-S10', ARRAY[[2, 0]], 10, NULL, 0, false, 190);
  PERFORM pg_temp.eq('7 no prices on the bill', pg_temp.back('NGR-R10', 'NGR-S10', ARRAY[[2, 95]], 190), 190.00);
  FOREACH m IN ARRAY ARRAY['EXCLUSIVE', 'INCLUSIVE'] LOOP
    UPDATE public.business_profile SET tax_mode = m WHERE tenant_id = t;
    q := CASE m WHEN 'EXCLUSIVE' THEN 531.00 ELSE 450.00 END;
    PERFORM pg_temp.sell('NGR-F' || m, ARRAY[[10, 100]], 100, NULL, 0, true, q * 2);
    PERFORM pg_temp.eq('7 ' || m || ' by the rule', pg_temp.back('NGR-FR' || m, 'NGR-F' || m, ARRAY[[5, 100]], 1), q);
    PERFORM pg_temp.sell('NGR-G' || m, ARRAY[[10, 100]], 100);
    PERFORM pg_temp.eq('7 ' || m || ' before the rule', pg_temp.back('NGR-GR' || m, 'NGR-G' || m, ARRAY[[5, 100]], 500), 500.00);
  END LOOP;
  RAISE EXCEPTION 'ALL OK 7 parts';
END $t$;
