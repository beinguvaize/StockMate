-- A till bill booked by the GST way it was made in (20270296). Side-effect-free: ends in
-- RAISE EXCEPTION, so it always rolls back ('ALL OK ...' or 'FAIL ...').
CREATE OR REPLACE FUNCTION pg_temp.eq(p_label text, p_got text, p_want text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF p_got IS DISTINCT FROM p_want THEN RAISE EXCEPTION 'FAIL %: got %, want %', p_label, p_got, p_want; END IF;
END $$;
CREATE OR REPLACE FUNCTION pg_temp.bill(p_b jsonb, p_id text, p_no text, p_paid numeric, p_more jsonb DEFAULT '{}') RETURNS jsonb LANGUAGE sql AS $$
  SELECT public.till_process_sale(p_b || jsonb_build_object('sale_id', p_id, 'bill_no', p_no, 'client_total', p_paid,
    'payments', jsonb_build_array(jsonb_build_object('method', 'CASH', 'amount', p_paid))) || p_more) $$;
CREATE OR REPLACE FUNCTION pg_temp.back(p_id text, p_n int, p_pid text, p_total numeric) RETURNS text LANGUAGE sql AS $$
  SELECT COALESCE(trim_scale((r ->> 'total_amount')::numeric)::text, r::text) FROM public.till_process_return(jsonb_build_object('return_id', p_id || '-R' || p_n, 'sale_id', p_id,
    'client_total', p_total, 'lines', jsonb_build_array(jsonb_build_object('product_id', p_pid, 'qty', 1)))) r $$;
DO $t$
DECLARE
  k  text := 'TW' || substr(md5(gen_random_uuid()::text), 1, 6) || '-';
  t  uuid := gen_random_uuid(); u uuid := gen_random_uuid(); w uuid := gen_random_uuid(); d uuid := gen_random_uuid();
  at text := to_char(now() - interval '1 hour', 'YYYY-MM-DD"T"HH24:MI:SSOF');
  no text := 'C1/' || right(public.current_indian_fy(((now() - interval '1 hour') AT TIME ZONE 'Asia/Kolkata')::date), 5) || '/';
  ways text[] := ARRAY['EXCLUSIVE', 'INCLUSIVE', 'NONE'];
  b jsonb; r jsonb; made text; shop text; n int := 0; total int; v_id text;
BEGIN
  INSERT INTO public.tenants (id, name, plan, status) VALUES (t, 'Till way', 'PRO', 'ACTIVE');
  INSERT INTO public.gl_accounts (tenant_id, code, name, type, category, normal_balance)
  SELECT t, c, c, y, y, x FROM (VALUES ('1000', 'ASSET', 'DEBIT'), ('1100', 'ASSET', 'DEBIT'), ('1200', 'ASSET', 'DEBIT'), ('1300', 'ASSET', 'DEBIT'), ('2000', 'LIABILITY', 'CREDIT'),
    ('2200', 'LIABILITY', 'CREDIT'), ('4000', 'REVENUE', 'CREDIT'), ('5000', 'EXPENSE', 'DEBIT')) a(c, y, x)
   WHERE NOT EXISTS (SELECT 1 FROM public.gl_accounts WHERE tenant_id = t);
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (u::text, 'owner', t, ARRAY['OWNER']);
  INSERT INTO public.business_profile (id, tenant_id, tax_mode) VALUES (k || 'BP', t, 'EXCLUSIVE');
  INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance, is_default) VALUES (k || 'CASH', t, 'Cash', 'CASH', 0, true);
  INSERT INTO public.inventory_locations (id, tenant_id, name, type) VALUES (w, t, 'W', 'WAREHOUSE');
  INSERT INTO public.products (id, tenant_id, name, "costPrice", "sellingPrice") VALUES (k || 'P1', t, 'thing', 5, 10);
  INSERT INTO public.inventory_balances (location_id, product_id, quantity, tenant_id) VALUES (w, k || 'P1', 1000, t);
  PERFORM set_config('request.jwt.claims', jsonb_build_object('sub', u, 'role', 'authenticated')::text, true), set_config('request.jwt.claim.sub', u::text, true);
  PERFORM public.till_register(d, 'Till 1');
  b := jsonb_build_object('device_id', d, 'billed_at', at, 'lines', jsonb_build_array(jsonb_build_object('product_id', k || 'P1', 'qty', 2, 'unit_price', 100, 'gst_rate', 18)));

  -- 1. no key: the shop's setting, no flag
  FOREACH shop IN ARRAY ways LOOP
    UPDATE public.business_profile SET tax_mode = shop WHERE tenant_id = t;
    n := n + 1; total := CASE shop WHEN 'EXCLUSIVE' THEN 236 ELSE 200 END;
    r := pg_temp.bill(b, k || 'SALE' || n, no || n, total);
    PERFORM pg_temp.eq('1 no key, shop ' || shop || ' ' || r::text, (r ->> 'ok') || ' ' || (r ->> 'total')::numeric::int || ' ' || (r ->> 'flags'), 'true ' || total || ' []');
  END LOOP;

  FOREACH shop IN ARRAY ways LOOP
    UPDATE public.business_profile SET tax_mode = shop WHERE tenant_id = t;
    FOREACH made IN ARRAY ways LOOP
      -- 2. booked as it was made: the total the customer paid, the way kept, a flag only when the two ways differ
      n := n + 1; v_id := k || 'SALE' || n; total := CASE made WHEN 'EXCLUSIVE' THEN 236 ELSE 200 END;
      r := pg_temp.bill(b, v_id, no || n, total, jsonb_build_object('tax_mode', made));
      PERFORM pg_temp.eq('2 made ' || made || ', shop ' || shop || ' ' || r::text, (r ->> 'ok') || ' ' || COALESCE((r ->> 'total')::numeric::int, 0) || ' ' || COALESCE(r ->> 'flags', ''),
        'true ' || total || CASE WHEN made = shop THEN ' []' ELSE ' ["GST_SETTING_CHANGED"]' END);
      PERFORM pg_temp.eq('2 kept', (SELECT gst_mode FROM public.sales WHERE id = v_id), made);
      PERFORM pg_temp.eq('2 the owner''s list', (SELECT string_agg(kind || ' ' || (detail ->> 'sold_in') || ' ' || (detail ->> 'shop_now'), ',') FROM public.till_bill_exceptions WHERE tenant_id = t AND ref_id = v_id),
        CASE WHEN made <> shop THEN 'GST_SETTING_CHANGED ' || made || ' ' || shop END);
      PERFORM pg_temp.eq('2 again', pg_temp.bill(b, v_id, no || n, total, jsonb_build_object('tax_mode', made)) ->> 'payload_differs', 'false');
      -- 3. returned in two parts: what was paid, and the till's figure is the server's
      PERFORM pg_temp.eq('3 one back, made ' || made || ', shop ' || shop, pg_temp.back(v_id, 1, k || 'P1', total / 2), (total / 2)::text);
      PERFORM pg_temp.eq('3 the other, made ' || made || ', shop ' || shop, pg_temp.back(v_id, 2, k || 'P1', total / 2), (total / 2)::text);
      PERFORM pg_temp.eq('3 no difference flagged', (SELECT count(*)::text FROM public.till_bill_exceptions WHERE tenant_id = t AND kind = 'TOTAL_DIFFERS'), '0');
    END LOOP;
  END LOOP;

  -- 4. anything else is refused; a null is no key
  FOREACH made IN ARRAY ARRAY['exclusive', 'GST', ''] LOOP
    n := n + 1;
    PERFORM pg_temp.eq('4 "' || made || '"', pg_temp.bill(b, k || 'SALE' || n, no || n, 200, jsonb_build_object('tax_mode', made)) ->> 'code', 'TILL_BILL_INVALID');
  END LOOP;
  n := n + 1;
  PERFORM pg_temp.eq('4 null', pg_temp.bill(b, k || 'SALE' || n, no || n, 200, jsonb_build_object('tax_mode', NULL)) ->> 'ok', 'true');

  RAISE EXCEPTION 'ALL OK 4 parts';
END $t$;
