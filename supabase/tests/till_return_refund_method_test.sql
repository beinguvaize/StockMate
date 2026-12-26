-- Till returns with a refund method and a shift (20270291). Side-effect-free: ends in
-- RAISE EXCEPTION, so it always rolls back ('ALL OK ...' or 'FAIL ...').
CREATE OR REPLACE FUNCTION pg_temp.as_user(p_u uuid) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claims', jsonb_build_object('sub', p_u, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', p_u::text, true);
END $$;
CREATE OR REPLACE FUNCTION pg_temp.eq(p_label text, p_got text, p_want text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF p_got IS DISTINCT FROM p_want THEN RAISE EXCEPTION 'FAIL %: got %, want %', p_label, p_got, p_want; END IF;
END $$;
CREATE OR REPLACE FUNCTION pg_temp.back(p_k text, p_id text, p_sale text, p_qty int, p_more jsonb DEFAULT '{}') RETURNS jsonb LANGUAGE sql AS $$
  SELECT public.till_process_return(jsonb_build_object('return_id', p_k || p_id, 'sale_id', p_k || p_sale,
    'lines', jsonb_build_array(jsonb_build_object('product_id', p_k || 'P1', 'qty', p_qty)))
    || CASE WHEN p_more ? 'shift_id' THEN jsonb_build_object('device_id', current_setting('tr.d')) ELSE '{}' END || p_more) $$;
-- what the shift should hold, as 'CASH 1300 CARD 100'
CREATE OR REPLACE FUNCTION pg_temp.holds(p_t uuid, p_shift uuid, p_open numeric) RETURNS text LANGUAGE sql AS $$
  SELECT string_agg(key || ' ' || trim_scale(value::numeric), ' ' ORDER BY key) FROM jsonb_each_text(public._till_shift_expected(p_t, p_shift, p_open)) $$;

DO $t$
DECLARE
  k  text := 'TR' || substr(md5(gen_random_uuid()::text), 1, 6) || '-';
  t  uuid := gen_random_uuid(); u uuid := gen_random_uuid(); s uuid := gen_random_uuid();
  w  uuid := gen_random_uuid(); d uuid := gen_random_uuid(); sh uuid := gen_random_uuid(); sh2 uuid := gen_random_uuid();
  d2 uuid := gen_random_uuid(); sh3 uuid := gen_random_uuid(); t2 uuid := gen_random_uuid(); u2 uuid := gen_random_uuid(); d3 uuid := gen_random_uuid(); sh4 uuid := gen_random_uuid();
  at text := to_char(now() - interval '1 hour', 'YYYY-MM-DD"T"HH24:MI:SSOF');
  fy text := right(public.current_indian_fy(((now() - interval '1 hour') AT TIME ZONE 'Asia/Kolkata')::date), 5);
  r  jsonb; n int := 0; x record;
BEGIN
  INSERT INTO public.tenants (id, name, plan, status) VALUES (t, 'Till returns', 'PRO', 'ACTIVE');
  INSERT INTO public.gl_accounts (tenant_id, code, name, type, category, normal_balance)
  SELECT t, c, c, y, y, b FROM (VALUES ('1000', 'ASSET', 'DEBIT'), ('1100', 'ASSET', 'DEBIT'), ('1200', 'ASSET', 'DEBIT'), ('1300', 'ASSET', 'DEBIT'), ('2000', 'LIABILITY', 'CREDIT'),
    ('2200', 'LIABILITY', 'CREDIT'), ('4000', 'REVENUE', 'CREDIT'), ('5000', 'EXPENSE', 'DEBIT')) a(c, y, b)
   WHERE NOT EXISTS (SELECT 1 FROM public.gl_accounts WHERE tenant_id = t);
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (u::text, 'owner', t, ARRAY['OWNER']), (s::text, 'staff', t, ARRAY['STAFF']);
  INSERT INTO public.business_profile (id, tenant_id, tax_mode) VALUES (k || 'BP', t, 'NONE');
  INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance, is_default) VALUES
    (k || 'CASH', t, 'Cash', 'CASH', 0, true), (k || 'UPI', t, 'UPI', 'UPI', 0, false), (k || 'BANK', t, 'Bank', 'BANK', 0, false);
  INSERT INTO public.inventory_locations (id, tenant_id, name, type) VALUES (w, t, 'W', 'WAREHOUSE');
  INSERT INTO public.products (id, tenant_id, name, "costPrice", "sellingPrice") VALUES (k || 'P1', t, 'thing', 5, 10);
  INSERT INTO public.inventory_balances (location_id, product_id, quantity, tenant_id) VALUES (w, k || 'P1', 1000, t);
  INSERT INTO public.clients (id, tenant_id, name) VALUES (k || 'C', t, 'one'), (k || 'D', t, 'owes');
  INSERT INTO public.tenants (id, name, plan, status) VALUES (t2, 'Another shop', 'PRO', 'ACTIVE');
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (u2::text, 'owner 2', t2, ARRAY['OWNER']);
  PERFORM pg_temp.as_user(u2);
  PERFORM public.till_register(d3, 'Till 9');
  PERFORM public.till_shift_open(jsonb_build_object('shift_id', sh4, 'device_id', d3, 'opened_at', at, 'opening_cash', 0));
  PERFORM set_config('tr.d', d::text, true);
  PERFORM pg_temp.as_user(u);
  PERFORM public.till_register(d, 'Till 1');
  PERFORM public.till_register(d2, 'Till 2');
  PERFORM public.till_shift_open(jsonb_build_object('shift_id', sh3, 'device_id', d2, 'opened_at', at, 'opening_cash', 200));
  PERFORM public.till_shift_open(jsonb_build_object('shift_id', sh, 'device_id', d, 'opened_at', at, 'opening_cash', 1000));
  PERFORM public.till_shift_open(jsonb_build_object('shift_id', sh2, 'device_id', d, 'opened_at', at, 'opening_cash', 0));

  -- five bills of 100
  FOR x IN SELECT * FROM (VALUES ('WALKIN', NULL, 'CASH'), ('NAMED', 'C', 'CASH'), ('CARD', NULL, 'CARD'), ('OWED', 'D', 'CREDIT'), ('PLAIN', NULL, 'CASH')) v(id, c, m) LOOP
    n := n + 1;
    r := public.till_process_sale(jsonb_strip_nulls(jsonb_build_object('sale_id', k || x.id, 'device_id', d, 'bill_no', 'C1/' || fy || '/' || n,
      'billed_at', at, 'shift_id', sh, 'customer_id', k || x.c,
      'lines', jsonb_build_array(jsonb_build_object('product_id', k || 'P1', 'qty', 10, 'unit_price', 10)),
      'payments', jsonb_build_array(jsonb_build_object('method', x.m, 'amount', 100)))));
    PERFORM pg_temp.eq('bill ' || x.id || ' ' || r::text, r ->> 'ok', 'true');
  END LOOP;
  PERFORM pg_temp.eq('0 before any return', pg_temp.holds(t, sh, 1000), 'CARD 100 CASH 1300');

  -- 1. nothing sent: as before, and no shift knows of it
  r := pg_temp.back(k, 'RET-1', 'PLAIN', 1);
  PERFORM pg_temp.eq('1 walk-in ' || r::text, (SELECT method || trim_scale(amount) || source FROM public.client_refunds WHERE id = 'RFD-' || k || 'RET-1'), 'CASH10RETURN');
  r := pg_temp.back(k, 'RET-2', 'NAMED', 1);
  PERFORM pg_temp.eq('1 named: no money ' || r::text, (SELECT count(*)::text FROM public.client_refunds WHERE return_id = k || 'RET-2'), '0');
  PERFORM pg_temp.eq('1 named: credit', trim_scale(public._client_balance(t, k || 'C'))::text, '-10');
  PERFORM pg_temp.eq('1 shift', pg_temp.holds(t, sh, 1000), 'CARD 100 CASH 1300');

  -- 2. walk-in by UPI and by card, in the shift
  r := pg_temp.back(k, 'RET-3', 'WALKIN', 2, jsonb_build_object('refund_method', 'upi', 'shift_id', sh));
  PERFORM pg_temp.eq('2 UPI ' || r::text, r ->> 'ok', 'true');
  r := pg_temp.back(k, 'RET-4', 'CARD', 3, jsonb_build_object('refund_method', 'CARD', 'shift_id', sh));
  PERFORM pg_temp.eq('2 card ' || r::text, r ->> 'ok', 'true');
  PERFORM pg_temp.eq('2 accounts', (SELECT string_agg(replace(account_id, k, '') || ' ' || direction || ' ' || trim_scale(amount), ', ' ORDER BY ref_id) FROM public.account_transactions
    WHERE tenant_id = t AND ref_type = 'CLIENT_REFUND' AND ref_id IN ('RFD-' || k || 'RET-3', 'RFD-' || k || 'RET-4')), 'UPI OUT 20, BANK OUT 30');
  PERFORM pg_temp.eq('2 shift', pg_temp.holds(t, sh, 1000), 'CARD 70 CASH 1300 UPI -20');

  -- 3. a named customer paid back in cash: credited and paid out, once
  FOR n IN 1..2 LOOP
    r := pg_temp.back(k, 'RET-5', 'NAMED', 4, jsonb_build_object('refund_method', 'CASH', 'shift_id', sh));
    PERFORM pg_temp.eq('3 sent ' || n || ' ' || r::text, r ->> 'duplicate', (n = 2)::text);
    PERFORM pg_temp.eq('3 row', (SELECT string_agg(replace(client_id, k, '') || method || trim_scale(amount) || source, ',') FROM public.client_refunds WHERE return_id = k || 'RET-5'), 'CCASH40RETURN');
    PERFORM pg_temp.eq('3 only the first return is still credit', trim_scale(public._client_balance(t, k || 'C'))::text, '-10');
    PERFORM pg_temp.eq('3 shift', pg_temp.holds(t, sh, 1000), 'CARD 70 CASH 1260 UPI -20');
  END LOOP;
  PERFORM pg_temp.eq('3 another shift', pg_temp.holds(t, sh2, 0), 'CASH 0');

  -- 4. kept as credit: no money, and the shift holds the same
  r := pg_temp.back(k, 'RET-6', 'NAMED', 1, jsonb_build_object('refund_method', 'CREDIT', 'shift_id', sh));
  PERFORM pg_temp.eq('4 credit ' || r::text, trim_scale(public._client_balance(t, k || 'C'))::text, '-20');
  PERFORM pg_temp.eq('4 shift', pg_temp.holds(t, sh, 1000), 'CARD 70 CASH 1260 UPI -20');

  -- 5. refused whole
  FOR x IN SELECT * FROM (VALUES
      ('RET-7', 'OWED', '{"refund_method": "CASH"}', 'REFUND_OVER_CREDIT'), ('RET-8', 'WALKIN', '{"refund_method": "GOLD"}', 'TILL_BILL_INVALID'),
      ('RET-9', 'WALKIN', '{"refund_method": "CREDIT"}', 'TILL_BILL_INVALID'), ('RET-10', 'WALKIN', '{"shift_id": "7"}', 'TILL_BILL_INVALID')) v(id, sale, more, code) LOOP
    r := pg_temp.back(k, x.id, x.sale, 1, x.more::jsonb);
    PERFORM pg_temp.eq('5 ' || x.id || ' ' || r::text, r ->> 'code', x.code);
    PERFORM pg_temp.eq('5 nothing written ' || x.id, (SELECT count(*)::text FROM public.sales_returns WHERE id = k || x.id), '0');
  END LOOP;

  -- 6. a cashier may pay a walk-in back; a named customer is refused, or booked and flagged
  PERFORM pg_temp.as_user(s);
  r := pg_temp.back(k, 'RET-11', 'WALKIN', 1, jsonb_build_object('refund_method', 'CASH', 'shift_id', sh));
  PERFORM pg_temp.eq('6 walk-in ' || r::text, r ->> 'ok', 'true');
  r := pg_temp.back(k, 'RET-12', 'NAMED', 1, jsonb_build_object('refund_method', 'CASH', 'shift_id', sh));
  PERFORM pg_temp.eq('6 refused ' || r::text, r ->> 'code', 'REFUND_NOT_ALLOWED');
  PERFORM pg_temp.eq('6 nothing written', (SELECT count(*)::text FROM public.sales_returns WHERE id = k || 'RET-12'), '0');
  CREATE OR REPLACE FUNCTION public._till_refund_without_right() RETURNS text LANGUAGE sql IMMUTABLE SET search_path TO 'public' AS $f$ SELECT 'FLAG'::text $f$;
  r := pg_temp.back(k, 'RET-12', 'NAMED', 1, jsonb_build_object('refund_method', 'CASH', 'shift_id', sh));
  PERFORM pg_temp.eq('6 booked ' || r::text, r ->> 'ok', 'true');
  PERFORM pg_temp.eq('6 on the list', (SELECT string_agg(kind || ' ' || status, ', ' ORDER BY kind) FROM public.till_bill_exceptions WHERE tenant_id = t AND ref_id = k || 'RET-12'), 'REFUND_NOT_ALLOWED OPEN, REFUSED RESOLVED');
  PERFORM pg_temp.eq('6 shift', pg_temp.holds(t, sh, 1000), 'CARD 70 CASH 1240 UPI -20');

  -- 7. the close uses it; a refund the owner deletes counts no more
  PERFORM pg_temp.as_user(u);
  r := public.till_shift_close(jsonb_build_object('shift_id', sh, 'closed_at', now(), 'bills_on_till', 5, 'counted', '{"CASH": 1240, "CARD": 70}'::jsonb, 'expected', '{"CASH": 1240, "CARD": 70}'::jsonb));
  PERFORM pg_temp.eq('7 cash and card agree ' || r::text, trim_scale((r -> 'difference' ->> 'CASH')::numeric) || ' ' || trim_scale((r -> 'difference' ->> 'CARD')::numeric), '0 0');
  PERFORM public.delete_client_refund(t, 'RFD-' || k || 'RET-5');
  PERFORM pg_temp.eq('7 deleted refund', pg_temp.holds(t, sh, 1000), 'CARD 70 CASH 1280 UPI -20');

  -- 8. a shift that is not this till's: booked, in no shift, on the owner's list
  FOR x IN SELECT * FROM (VALUES ('RET-20', sh3, d::text, 'OTHER_TILL'), ('RET-21', gen_random_uuid(), d::text, 'UNKNOWN'), ('RET-22', sh4, d::text, 'UNKNOWN'),
      ('RET-23', sh4, d3::text, 'UNKNOWN'), ('RET-24', sh, NULL, 'NO_DEVICE'), ('RET-25', sh3, d2::text, NULL)) v(id, shift, dev, why) LOOP
    r := pg_temp.back(k, x.id, 'PLAIN', 1, jsonb_build_object('refund_method', 'CASH', 'shift_id', x.shift, 'device_id', x.dev));
    PERFORM pg_temp.eq('8 booked ' || x.id || ' ' || r::text, r ->> 'ok', 'true');
    PERFORM pg_temp.eq('8 list ' || x.id, (SELECT string_agg(kind || ' ' || (detail ->> 'reason') || ' ' || (detail ->> 'amount')::numeric::int, ',')
      FROM public.till_bill_exceptions WHERE tenant_id = t AND ref_id = k || x.id), 'SHIFT_NOT_COUNTED ' || x.why || ' 10');
    PERFORM pg_temp.eq('8 paid back ' || x.id, (SELECT count(*)::text FROM public.client_refunds WHERE id = 'RFD-' || k || x.id AND deleted_at IS NULL), '1');
  END LOOP;
  PERFORM pg_temp.eq('8 this till', pg_temp.holds(t, sh, 1000), 'CARD 70 CASH 1280 UPI -20');
  PERFORM pg_temp.eq('8 the other till: only its own', pg_temp.holds(t, sh3, 200), 'CASH 190');
  PERFORM pg_temp.eq('8 the other shop', pg_temp.holds(t2, sh4, 0), 'CASH 0');
  PERFORM pg_temp.eq('8 the other shop''s list', (SELECT count(*)::text FROM public.till_bill_exceptions WHERE tenant_id = t2), '0');

  -- 9. the same return again: said to differ when it does, booked once
  n := (SELECT count(*) FROM public.sales_returns WHERE tenant_id = t);
  FOR x IN SELECT * FROM (VALUES
      (1, 'RET-3', 'WALKIN', 2, jsonb_build_object('refund_method', 'upi', 'shift_id', sh), false),
      (2, 'RET-3', 'WALKIN', 2, jsonb_build_object('refund_method', 'CASH', 'shift_id', sh), true),
      (3, 'RET-3', 'WALKIN', 2, jsonb_build_object('refund_method', 'upi', 'shift_id', sh2), true),
      (4, 'RET-4', 'CARD', 1, jsonb_build_object('refund_method', 'CARD', 'shift_id', sh), true),
      (5, 'RET-1', 'PLAIN', 1, '{}'::jsonb, false),
      (6, 'RET-1', 'PLAIN', 1, jsonb_build_object('refund_method', 'CASH', 'shift_id', sh), true)) v(i, id, sale, q, more, dif) ORDER BY i LOOP
    r := pg_temp.back(k, x.id, x.sale, x.q, x.more);
    PERFORM pg_temp.eq('9.' || x.i || ' ' || r::text, (r ->> 'duplicate') || ' ' || (r ->> 'payload_differs'), 'true ' || x.dif);
    PERFORM pg_temp.eq('9.' || x.i || ' list', (EXISTS (SELECT 1 FROM public.till_bill_exceptions WHERE tenant_id = t AND op = 'RETURN' AND ref_id = k || x.id AND kind = 'DUPLICATE_DIFFERS' AND status = 'OPEN'))::text, x.dif::text);
  END LOOP;
  PERFORM pg_temp.eq('9 booked once', (SELECT count(*)::text FROM public.sales_returns WHERE tenant_id = t), n::text);
  PERFORM pg_temp.eq('9 the shift', pg_temp.holds(t, sh, 1000), 'CARD 70 CASH 1280 UPI -20');
  -- booked before 20270291: no row; sent again with a method and a shift
  DELETE FROM public.till_returns WHERE tenant_id = t AND return_id = k || 'RET-2';
  PERFORM pg_temp.eq('9 from before, the same', pg_temp.back(k, 'RET-2', 'NAMED', 1) ->> 'payload_differs', 'false');
  PERFORM pg_temp.eq('9 from before, with a shift', pg_temp.back(k, 'RET-2', 'NAMED', 1, jsonb_build_object('refund_method', 'CASH', 'shift_id', sh)) ->> 'payload_differs', 'true');

  -- 10. more than is left (two tills at once: the runner)
  PERFORM pg_temp.eq('10 too many', pg_temp.back(k, 'RET-30', 'PLAIN', 9) ->> 'code', 'TILL_RETURN_TOO_MANY');

  -- 11. with 20270253: the bill has less left (5) than the goods are worth (10), and the till paid 10 in cash
  IF to_regprocedure('public.sales_return_refund_capped(text,uuid,text,text,numeric)') IS NULL THEN RAISE EXCEPTION 'ALL OK 10 parts'; END IF;
  r := public.till_process_sale(jsonb_build_object('sale_id', k || 'CUT', 'device_id', d, 'bill_no', 'C1/' || fy || '/6', 'billed_at', at, 'shift_id', sh2, 'customer_id', k || 'C',
    'lines', jsonb_build_array(jsonb_build_object('product_id', k || 'P1', 'qty', 10, 'unit_price', 10)), 'payments', '[{"method": "CASH", "amount": 100}]'::jsonb));
  PERFORM pg_temp.eq('11 bill ' || r::text, r ->> 'ok', 'true');
  r := pg_temp.back(k, 'RET-40', 'CUT', 5);
  PERFORM set_config('app.restoring', 'on', true);  -- as an older return would come back from a backup
  UPDATE public.sales_returns SET total_amount = 95 WHERE id = k || 'RET-40';
  PERFORM set_config('app.restoring', '', true);
  r := pg_temp.back(k, 'RET-41', 'CUT', 1, jsonb_build_object('refund_method', 'CASH', 'shift_id', sh2, 'client_total', '10.00'));
  PERFORM pg_temp.eq('11 booked ' || r::text, (r ->> 'ok') || ' ' || trim_scale((r ->> 'total_amount')::numeric), 'true 5');
  PERFORM pg_temp.eq('11 paid back', (SELECT method || trim_scale(amount) || source FROM public.client_refunds WHERE return_id = k || 'RET-41'), 'CASH5RETURN');
  PERFORM pg_temp.eq('11 shift', pg_temp.holds(t, sh2, 0), 'CASH 95');
  PERFORM pg_temp.eq('11 list', (SELECT string_agg(code || ': ' || message, ', ') FROM public.till_bill_exceptions WHERE tenant_id = t AND ref_id = k || 'RET-41'),
    'REFUND_CUT: Till paid Rs 5.00 more than the bill had left: enter it by hand. Rs 5.00 was booked.');

  RAISE EXCEPTION 'ALL OK 11 parts';
END $t$;
