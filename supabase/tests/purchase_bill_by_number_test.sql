-- Which bill a new purchase line joins (20270303). Ends in RAISE EXCEPTION, so it always
-- rolls back: 'RESULT n of m wrong'. Each check is a NOTICE: ok or WRONG.
CREATE TEMP TABLE res (n serial, ok boolean) ON COMMIT PRESERVE ROWS;
CREATE OR REPLACE FUNCTION pg_temp.eq(p_label text, p_got text, p_want text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO res (ok) VALUES (p_got IS NOT DISTINCT FROM p_want);
  RAISE NOTICE '%', CASE WHEN p_got IS NOT DISTINCT FROM p_want THEN 'ok     ' || p_label ELSE 'WRONG  ' || p_label || ': ' || COALESCE(p_got, 'none') || ', want ' || COALESCE(p_want, 'none') END;
END $$;
CREATE TEMP TABLE shop (t uuid, u uuid, other uuid) ON COMMIT PRESERVE ROWS;
INSERT INTO shop VALUES (gen_random_uuid(), gen_random_uuid(), gen_random_uuid());
-- One line as web, phone and the desktop queue send it (process_purchase, no bill_id), then
-- its time set as if p_ago had gone by, so that lines of one test do not share a moment.
CREATE OR REPLACE FUNCTION pg_temp.buy(p_id text, p_no text, p_sup text, p_ago interval, p_pay text DEFAULT 'CREDIT', p_date text DEFAULT '2026-12-20', p_round numeric DEFAULT NULL) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM public.process_purchase(p_id => p_id, p_product_id => 'PBN-P', p_quantity => 1, p_total_amount => 100, p_supplier_id => p_sup, p_payment_type => p_pay,
    p_date => p_date, p_notes => NULL, p_user_id => (SELECT u::text FROM shop), p_tenant_id => (SELECT t FROM shop), p_bill_no => p_no, p_round_off => p_round);
  UPDATE public.purchases SET created_at = now() - p_ago WHERE id = p_id;
END $$;
-- the bills of a supplier: lines of one bill joined by +, bills by a space
CREATE OR REPLACE FUNCTION pg_temp.bills(p_sup text) RETURNS text LANGUAGE sql AS $$
  SELECT string_agg(l, ' ' ORDER BY l) FROM (SELECT string_agg(split_part(id, '-', 3), '+' ORDER BY id) AS l FROM public.purchases WHERE supplier_id = p_sup AND deleted_at IS NULL GROUP BY tenant_id, COALESCE(bill_id, 'none ' || id)) x $$;

DO $t$
DECLARE t uuid := (SELECT s.t FROM shop s); u uuid := (SELECT s.u FROM shop s); o uuid := (SELECT s.other FROM shop s); m text;
BEGIN
  INSERT INTO public.tenants (id, name, plan, status) VALUES (t, 'one', 'PRO', 'ACTIVE'), (o, 'two', 'PRO', 'ACTIVE');
  INSERT INTO public.gl_accounts (tenant_id, code, name, type, category, normal_balance)
  SELECT s, c, c, y, y, b FROM unnest(ARRAY[t, o]) s, (VALUES ('1000', 'ASSET', 'DEBIT'), ('1100', 'ASSET', 'DEBIT'), ('1200', 'ASSET', 'DEBIT'), ('1250', 'ASSET', 'DEBIT'), ('1300', 'ASSET', 'DEBIT'), ('2000', 'LIABILITY', 'CREDIT'),
    ('2200', 'LIABILITY', 'CREDIT'), ('4000', 'REVENUE', 'CREDIT'), ('5000', 'EXPENSE', 'DEBIT')) a(c, y, b) WHERE NOT EXISTS (SELECT 1 FROM public.gl_accounts g WHERE g.tenant_id = s);
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (u::text, 'owner', t, ARRAY['OWNER']);
  INSERT INTO public.business_profile (id, tenant_id, tax_mode) VALUES ('PBN-BP', t, 'NONE');
  INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance, is_default) VALUES ('PBN-CASH', t, 'Cash', 'CASH', 0, true), ('PBN-CASH2', o, 'Cash', 'CASH', 0, true);
  INSERT INTO public.inventory_locations (tenant_id, name, type) VALUES (t, 'W', 'WAREHOUSE');
  INSERT INTO public.products (id, tenant_id, name, "costPrice", "sellingPrice") VALUES ('PBN-P', t, 'p', 5, 10);
  INSERT INTO public.suppliers (id, tenant_id, name) SELECT 'PBN-S' || i, t, 's' || i FROM generate_series(1, 30) i;
  PERFORM set_config('request.jwt.claims', jsonb_build_object('sub', u, 'role', 'authenticated')::text, true), set_config('request.jwt.claim.sub', u::text, true);

  -- the fault
  PERFORM pg_temp.buy('PBN-1-a', 'B77', 'PBN-S1', '3 min'), pg_temp.buy('PBN-1-b', 'B88', 'PBN-S1', '2 min');
  PERFORM pg_temp.eq('B77, then B88: two bills', pg_temp.bills('PBN-S1'), 'a b');
  PERFORM pg_temp.buy('PBN-2-a', 'B77', 'PBN-S2', '5 min'), pg_temp.buy('PBN-2-b', 'B77', 'PBN-S2', '4 min'), pg_temp.buy('PBN-2-c', 'B88', 'PBN-S2', '3 min'), pg_temp.buy('PBN-2-d', 'B88', 'PBN-S2', '2 min');
  PERFORM pg_temp.eq('two bills of two lines each', pg_temp.bills('PBN-S2'), 'a+b c+d');
  PERFORM pg_temp.buy('PBN-3-a', 'B77', 'PBN-S3', '5 min'), pg_temp.buy('PBN-3-b', 'B88', 'PBN-S3', '4 min'), pg_temp.buy('PBN-3-c', 'B77', 'PBN-S3', '3 min'), pg_temp.buy('PBN-3-d', 'B88', 'PBN-S3', '2 min');
  PERFORM pg_temp.eq('two devices, lines in turn: each line finds its own bill', pg_temp.bills('PBN-S3'), 'a+c b+d');
  PERFORM pg_temp.buy('PBN-4-a', 'B77', 'PBN-S4', '3 min', 'CREDIT', '2026-12-20', 0.60);
  BEGIN PERFORM pg_temp.buy('PBN-4-b', 'B88', 'PBN-S4', '2 min', 'CREDIT', '2026-12-20', 0.60); m := 'saved'; EXCEPTION WHEN OTHERS THEN m := SQLERRM; END;
  PERFORM pg_temp.eq('a round-off of 0.60 on each: the second bill is saved', m, 'saved');
  PERFORM pg_temp.buy('PBN-16-a', 'B77', 'PBN-S21', '3 min', 'CREDIT', '2026-12-20', 0.60);
  BEGIN PERFORM pg_temp.buy('PBN-16-b', 'B77', 'PBN-S21', '2 min', 'CREDIT', '2026-12-20', 0.60); m := 'saved'; EXCEPTION WHEN OTHERS THEN m := SQLERRM; END;
  PERFORM pg_temp.eq('the same on two lines of one bill: still refused', m, 'PURCHASE_ROUND_OFF_TOO_BIG: this bill''s round-off would be 1.20 (at most 1.00 either way)');

  -- a bill of several lines is never split
  PERFORM pg_temp.buy('PBN-5-a', 'B77', 'PBN-S5', '4 min'), pg_temp.buy('PBN-5-b', 'B77', 'PBN-S5', '3 min'), pg_temp.buy('PBN-5-c', 'B77', 'PBN-S5', '2 min');
  PERFORM pg_temp.eq('three lines, one number: one bill', pg_temp.bills('PBN-S5'), 'a+b+c');
  PERFORM pg_temp.buy('PBN-6-a', NULL, 'PBN-S6', '4 min'), pg_temp.buy('PBN-6-b', NULL, 'PBN-S6', '3 min'), pg_temp.buy('PBN-6-c', NULL, 'PBN-S6', '2 min');
  PERFORM pg_temp.eq('three lines, no number (so also a duplicate of such a bill): one bill', pg_temp.bills('PBN-S6'), 'a+b+c');
  PERFORM pg_temp.buy('PBN-7-a', NULL, 'PBN-S7', '4 min'), pg_temp.buy('PBN-7-b', '', 'PBN-S7', '3 min'), pg_temp.buy('PBN-7-c', '  ', 'PBN-S7', '2 min');
  PERFORM pg_temp.eq('empty or spaces is no number', pg_temp.bills('PBN-S7'), 'a+b+c');
  PERFORM pg_temp.buy('PBN-8-a', 'b77', 'PBN-S8', '4 min'), pg_temp.buy('PBN-8-b', ' B77 ', 'PBN-S8', '3 min');
  PERFORM pg_temp.eq('capitals and spaces do not count', pg_temp.bills('PBN-S8'), 'a+b');

  -- a number on one side only
  PERFORM pg_temp.buy('PBN-9-a', 'B77', 'PBN-S9', '3 min'), pg_temp.buy('PBN-9-b', NULL, 'PBN-S9', '2 min');
  PERFORM pg_temp.eq('B77, then none (Duplicate purchase of it): two bills', pg_temp.bills('PBN-S9'), 'a b');
  PERFORM pg_temp.buy('PBN-10-a', NULL, 'PBN-S10', '3 min'), pg_temp.buy('PBN-10-b', 'B77', 'PBN-S10', '2 min');
  PERFORM pg_temp.eq('none, then B77: two bills', pg_temp.bills('PBN-S10'), 'a b');
  PERFORM pg_temp.buy('PBN-11-a', NULL, 'PBN-S11', '4 min'), pg_temp.buy('PBN-11-b', 'B77', 'PBN-S11', '3 min'), pg_temp.buy('PBN-11-c', NULL, 'PBN-S11', '2 min');
  PERFORM pg_temp.eq('none, B77, none: the two without a number are one', pg_temp.bills('PBN-S11'), 'a+c b');

  -- what kept bills apart before still does, with the same number
  PERFORM pg_temp.buy('PBN-12-a', 'B77', 'PBN-S12', '11 min'), pg_temp.buy('PBN-12-b', 'B77', 'PBN-S12', '0 min');
  PERFORM pg_temp.eq('eleven minutes later', pg_temp.bills('PBN-S12'), 'a b');
  PERFORM pg_temp.buy('PBN-13-a', 'B77', 'PBN-S13', '3 min'), pg_temp.buy('PBN-13-b', 'B77', 'PBN-S13', '2 min', 'CASH');
  PERFORM pg_temp.eq('another payment type', pg_temp.bills('PBN-S13'), 'a b');
  PERFORM pg_temp.buy('PBN-14-a', 'B77', 'PBN-S14', '3 min'), pg_temp.buy('PBN-14-b', 'B77', 'PBN-S14', '2 min', 'CREDIT', '2026-12-21');
  PERFORM pg_temp.eq('another date', pg_temp.bills('PBN-S14'), 'a b');
  PERFORM pg_temp.buy('PBN-15-a', 'B77', 'PBN-S15', '3 min'), pg_temp.buy('PBN-15-b', 'B77', 'PBN-S16', '2 min');
  PERFORM pg_temp.eq('another supplier', (SELECT count(DISTINCT bill_id)::text FROM public.purchases WHERE id LIKE 'PBN-15-%'), '2');
  PERFORM pg_temp.buy('PBN-17-a', 'B77', 'PBN-S17', '3 min');
  INSERT INTO public.purchases (id, tenant_id, supplier_id, date, payment_type, bill_no, total_amount, quantity, paid_amount) VALUES ('PBN-17-b', o, 'PBN-S17', '2026-12-20', 'CREDIT', 'B77', 1, 1, 0);
  PERFORM pg_temp.eq('another shop', pg_temp.bills('PBN-S17'), 'a b');
  PERFORM pg_temp.buy('PBN-18-a', 'B77', 'PBN-S18', '3 min');
  UPDATE public.purchases SET deleted_at = now() WHERE id = 'PBN-18-a';
  PERFORM pg_temp.buy('PBN-18-b', 'B77', 'PBN-S18', '2 min');
  PERFORM pg_temp.eq('a deleted bill is not joined', (SELECT bill_id FROM public.purchases WHERE id = 'PBN-18-b'), 'PBN-18-b');

  -- a bill_id that is given stays; a restore writes what was saved
  PERFORM pg_temp.buy('PBN-19-a', 'B77', 'PBN-S19', '3 min');
  INSERT INTO public.purchases (id, tenant_id, supplier_id, date, payment_type, bill_no, total_amount, quantity, paid_amount, bill_id) VALUES ('PBN-19-b', t, 'PBN-S19', '2026-12-20', 'CREDIT', 'B77', 1, 1, 0, 'PBN-19-x');
  PERFORM pg_temp.eq('a bill_id that is sent stays', (SELECT bill_id FROM public.purchases WHERE id = 'PBN-19-b'), 'PBN-19-x');
  PERFORM set_config('app.restoring', 'on', true);
  INSERT INTO public.purchases (id, tenant_id, supplier_id, date, payment_type, bill_no, total_amount, quantity, paid_amount) VALUES ('PBN-19-c', t, 'PBN-S19', '2026-12-20', 'CREDIT', 'B77', 1, 1, 0);
  PERFORM set_config('app.restoring', '', true);
  PERFORM pg_temp.eq('stands aside during a restore', (SELECT bill_id FROM public.purchases WHERE id = 'PBN-19-c'), NULL);

  -- the number typed between two Saves of one bill: the web puts the later line on the first one's bill afterwards (saveBill.js, joinFirstBill)
  PERFORM pg_temp.buy('PBN-20-a', NULL, 'PBN-S20', '3 min'), pg_temp.buy('PBN-20-b', 'B77', 'PBN-S20', '2 min');
  UPDATE public.purchases SET bill_id = 'PBN-20-a' WHERE id = 'PBN-20-b';
  PERFORM pg_temp.buy('PBN-20-c', 'B77', 'PBN-S20', '1 min');
  PERFORM pg_temp.eq('put together afterwards: stays one bill, and the next line with that number joins it', pg_temp.bills('PBN-S20'), 'a+b+c');

  RAISE EXCEPTION 'RESULT % of % wrong', (SELECT count(*) FROM res WHERE NOT ok), (SELECT count(*) FROM res);
END $t$;
