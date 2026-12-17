-- ==============================================================
-- A bill's date must be a real date (20270223)
-- ==============================================================
-- One DO block ending in RAISE EXCEPTION: always rolls back. DEV only.
--
--   a  process_sale refuses a date that is not real (year 0000, '', 30 Feb,
--      17/12/2026, text) with SALE_DATE_BAD and the sentence; nothing is
--      written
--   b  process_sale accepts YYYY-MM-DD, an ISO timestamp (older clients),
--      NULL (= today, as before) and, as before this migration, ANY real
--      date: 1970-01-01 (a till with a reset clock), 1999-12-31 and a date
--      far in the future save and post on their own day. No range here: a
--      wrong clock must not turn a paid bill into "not sent".
--   c  edit_sale refuses a bad date and leaves the bill exactly as it was;
--      NULL keeps the date; a good date is saved; the range applies only
--      when the date changes: moving a bill to 1999-12-31 or past today + 1
--      year is refused, but the 1970 and far-future bills edit as before
--      when their date is left alone (same day, or as an ISO timestamp)
--   d  post_sale_to_ledger: a direct write of a bad date is refused with the
--      sentence (never booked as today); an old but real date still posts
--   e  restore: with app.restoring on, a bill dated 0000-01-01 is put back
--      (the trigger stands aside, as before)
--   f  the three bodies: one of each (no overload), the check is the only
--      change to process_sale / edit_sale

CREATE OR REPLACE FUNCTION pg_temp.eqt(p_label text, p_got text, p_want text) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  IF p_got IS DISTINCT FROM p_want THEN
    RAISE EXCEPTION 'FAIL %: got % want %', p_label, p_got, p_want;
  END IF;
END $$;

-- hint|message of an error, or NULL when it ran
CREATE OR REPLACE FUNCTION pg_temp.try_sql(p_sql text) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE v_msg text; v_hint text;
BEGIN
  EXECUTE p_sql;
  RETURN NULL;
EXCEPTION WHEN others THEN
  GET STACKED DIAGNOSTICS v_msg = MESSAGE_TEXT, v_hint = PG_EXCEPTION_HINT;
  RETURN COALESCE(v_hint, '') || '|' || v_msg;
END $$;

CREATE OR REPLACE FUNCTION pg_temp.sell_sql(p_id text, p_date text, p_method text) RETURNS text
LANGUAGE sql AS $$
  SELECT format($q$SELECT public.process_sale(p_id => %L, p_shop_id => NULL, p_items => '[]'::jsonb,
    p_total_amount => 100, p_payment_method => %L, p_payment_status => 'PAID', p_date => %L,
    p_user_id => %L::uuid, p_tenant_id => %L::uuid, p_paid_amount => 100)$q$,
    p_id, p_method, p_date, current_setting('bd_test.user'), current_setting('bd_test.tenant'))
$$;

DO $t$
DECLARE
  tag text := substr(md5(gen_random_uuid()::text), 1, 6);
  t   uuid := gen_random_uuid();
  u   uuid := gen_random_uuid();
  k   text;
  r   text;
  bad text;
  i   int := 0;
  today date := (now() AT TIME ZONE 'Asia/Kolkata')::date;
  snap text;
  ok  text[] := ARRAY[]::text[];
  SENT constant text := 'SALE_DATE_BAD|The bill date is not a real date. Pick the date again.';
BEGIN
  k := 'BD' || tag || '-';
  PERFORM set_config('bd_test.tenant', t::text, true);
  PERFORM set_config('bd_test.user', u::text, true);
  INSERT INTO public.tenants (id, name, slug) VALUES (t, 'Bill date test ' || tag, 'bd-test-' || tag);
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (u::text, 'bd test owner', t, ARRAY['OWNER']);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', u, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', u::text, true);
  INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance, is_default)
  VALUES (k || 'CASH', t, 'Cash', 'CASH', 0, true);

  -- a
  FOREACH bad IN ARRAY ARRAY['0000-06-15', '', '2026-02-30', '17/12/2026', 'today', '2026-12-0']
  LOOP
    i := i + 1;
    r := pg_temp.try_sql(pg_temp.sell_sql(k || 'A' || i, bad, 'CASH'));
    PERFORM pg_temp.eqt('a ' || quote_literal(bad), r, SENT);
    r := pg_temp.try_sql(pg_temp.sell_sql(k || 'AC' || i, bad, 'CREDIT'));
    PERFORM pg_temp.eqt('a credit ' || quote_literal(bad), r, SENT);
  END LOOP;
  PERFORM pg_temp.eqt('a nothing written: sales', (SELECT count(*)::text FROM public.sales WHERE tenant_id = t), '0');
  PERFORM pg_temp.eqt('a nothing written: cash book', (SELECT count(*)::text FROM public.account_transactions WHERE tenant_id = t), '0');
  PERFORM pg_temp.eqt('a nothing written: journals', (SELECT count(*)::text FROM public.gl_journals WHERE tenant_id = t), '0');
  ok := ok || format('a: %s bad dates refused (cash and credit) with the sentence; nothing written', i);

  -- b
  PERFORM pg_temp.eqt('b plain', pg_temp.try_sql(pg_temp.sell_sql(k || 'B1', '2026-12-01', 'CASH')), NULL);
  PERFORM pg_temp.eqt('b iso timestamp', pg_temp.try_sql(pg_temp.sell_sql(k || 'B2', '2026-05-05T01:41:45.850Z', 'CASH')), NULL);
  PERFORM pg_temp.eqt('b today + 1 year', pg_temp.try_sql(pg_temp.sell_sql(k || 'B3', to_char(today + interval '1 year', 'YYYY-MM-DD'), 'CASH')), NULL);
  PERFORM pg_temp.eqt('b 2000-01-01', pg_temp.try_sql(pg_temp.sell_sql(k || 'B4', '2000-01-01', 'CASH')), NULL);
  PERFORM pg_temp.eqt('b NULL', pg_temp.try_sql(format($q$SELECT public.process_sale(p_id => %L, p_shop_id => NULL, p_items => '[]'::jsonb,
    p_total_amount => 100, p_payment_method => 'CASH', p_payment_status => 'PAID', p_date => NULL,
    p_user_id => %L::uuid, p_tenant_id => %L::uuid, p_paid_amount => 100)$q$, k || 'B5', u, t)), NULL);
  PERFORM pg_temp.eqt('b cash book dates', (SELECT string_agg(a.date::text, ',' ORDER BY s.id) FROM public.sales s
     JOIN public.account_transactions a ON a.ref_id = s.id AND a.tenant_id = t WHERE s.id IN (k || 'B1', k || 'B2', k || 'B4')),
     '2026-12-01,2026-05-05,2000-01-01');
  PERFORM pg_temp.eqt('b NULL books today', (SELECT a.date::text FROM public.account_transactions a WHERE a.ref_id = k || 'B5'), CURRENT_DATE::text);
  -- a till with a wrong clock: saved and booked exactly as before 20270223
  PERFORM pg_temp.eqt('b 1970', pg_temp.try_sql(pg_temp.sell_sql(k || 'B6', '1970-01-01', 'CASH')), NULL);
  PERFORM pg_temp.eqt('b 1999-12-31', pg_temp.try_sql(pg_temp.sell_sql(k || 'B7', '1999-12-31', 'CASH')), NULL);
  PERFORM pg_temp.eqt('b far future', pg_temp.try_sql(pg_temp.sell_sql(k || 'B8', '2099-06-15', 'CASH')), NULL);
  PERFORM pg_temp.eqt('b today + 1 year + 1 day', pg_temp.try_sql(pg_temp.sell_sql(k || 'B9', to_char(today + interval '1 year' + interval '1 day', 'YYYY-MM-DD'), 'CREDIT')), NULL);
  PERFORM pg_temp.eqt('b wrong-clock bills stored as sent', (SELECT string_agg(date, ',' ORDER BY id) FROM public.sales
     WHERE id IN (k || 'B6', k || 'B7', k || 'B8')), '1970-01-01,1999-12-31,2099-06-15');
  PERFORM pg_temp.eqt('b wrong-clock bills booked on their day', (SELECT string_agg(a.date::text, ',' ORDER BY s.id) FROM public.sales s
     JOIN public.account_transactions a ON a.ref_id = s.id AND a.tenant_id = t WHERE s.id IN (k || 'B6', k || 'B7', k || 'B8')),
     '1970-01-01,1999-12-31,2099-06-15');
  ok := ok || 'b: YYYY-MM-DD, ISO timestamp, 2000-01-01, today + 1 year accepted; NULL = today; 1970-01-01, 1999-12-31, 2099-06-15, today + 1 year + 1 day save and book on their day as before'::text;

  -- c
  SELECT md5(to_jsonb(s)::text) INTO snap FROM public.sales s WHERE id = k || 'B1';
  r := pg_temp.try_sql(format($q$SELECT public.edit_sale(p_id => %L, p_items => '[]'::jsonb, p_total_amount => 90, p_payment_method => 'CASH',
    p_payment_status => 'PAID', p_paid_amount => 90, p_date => '0000-01-01', p_shop_id => NULL, p_user_id => %L::uuid, p_tenant_id => %L::uuid)$q$, k || 'B1', u, t));
  PERFORM pg_temp.eqt('c edit refused', r, SENT);
  PERFORM pg_temp.eqt('c bill untouched', (SELECT md5(to_jsonb(s)::text) FROM public.sales s WHERE id = k || 'B1'), snap);
  PERFORM public.edit_sale(p_id => k || 'B1', p_items => '[]'::jsonb, p_total_amount => 90, p_payment_method => 'CASH',
    p_payment_status => 'PAID', p_paid_amount => 90, p_date => NULL, p_shop_id => NULL, p_user_id => u, p_tenant_id => t);
  PERFORM pg_temp.eqt('c NULL keeps the date', (SELECT date FROM public.sales WHERE id = k || 'B1'), '2026-12-01');
  PERFORM public.edit_sale(p_id => k || 'B1', p_items => '[]'::jsonb, p_total_amount => 90, p_payment_method => 'CASH',
    p_payment_status => 'PAID', p_paid_amount => 90, p_date => '2026-12-02', p_shop_id => NULL, p_user_id => u, p_tenant_id => t);
  PERFORM pg_temp.eqt('c good date saved', (SELECT date FROM public.sales WHERE id = k || 'B1'), '2026-12-02');
  -- the range only when the date changes
  SELECT md5(to_jsonb(s)::text) INTO snap FROM public.sales s WHERE id = k || 'B1';
  r := pg_temp.try_sql(format($q$SELECT public.edit_sale(p_id => %L, p_items => '[]'::jsonb, p_total_amount => 90, p_payment_method => 'CASH',
    p_payment_status => 'PAID', p_paid_amount => 90, p_date => '1999-12-31', p_shop_id => NULL, p_user_id => %L::uuid, p_tenant_id => %L::uuid)$q$, k || 'B1', u, t));
  PERFORM pg_temp.eqt('c moved to 1999 refused', r, SENT);
  r := pg_temp.try_sql(format($q$SELECT public.edit_sale(p_id => %L, p_items => '[]'::jsonb, p_total_amount => 90, p_payment_method => 'CASH',
    p_payment_status => 'PAID', p_paid_amount => 90, p_date => %L, p_shop_id => NULL, p_user_id => %L::uuid, p_tenant_id => %L::uuid)$q$,
    k || 'B1', to_char(today + interval '1 year' + interval '1 day', 'YYYY-MM-DD'), u, t));
  PERFORM pg_temp.eqt('c moved past a year ahead refused', r, SENT);
  PERFORM pg_temp.eqt('c bill untouched after range refusals', (SELECT md5(to_jsonb(s)::text) FROM public.sales s WHERE id = k || 'B1'), snap);
  PERFORM pg_temp.eqt('c 1970 bill, date left alone', pg_temp.try_sql(format($q$SELECT public.edit_sale(p_id => %L, p_items => '[]'::jsonb, p_total_amount => 80, p_payment_method => 'CASH',
    p_payment_status => 'PAID', p_paid_amount => 80, p_date => '1970-01-01', p_shop_id => NULL, p_user_id => %L::uuid, p_tenant_id => %L::uuid)$q$, k || 'B6', u, t)), NULL);
  PERFORM pg_temp.eqt('c 2099 bill, same day as a timestamp', pg_temp.try_sql(format($q$SELECT public.edit_sale(p_id => %L, p_items => '[]'::jsonb, p_total_amount => 80, p_payment_method => 'CASH',
    p_payment_status => 'PAID', p_paid_amount => 80, p_date => '2099-06-15T10:00:00.000Z', p_shop_id => NULL, p_user_id => %L::uuid, p_tenant_id => %L::uuid)$q$, k || 'B8', u, t)), NULL);
  PERFORM pg_temp.eqt('c 1970 bill, date NULL', pg_temp.try_sql(format($q$SELECT public.edit_sale(p_id => %L, p_items => '[]'::jsonb, p_total_amount => 70, p_payment_method => 'CASH',
    p_payment_status => 'PAID', p_paid_amount => 70, p_date => NULL, p_shop_id => NULL, p_user_id => %L::uuid, p_tenant_id => %L::uuid)$q$, k || 'B6', u, t)), NULL);
  PERFORM pg_temp.eqt('c edited wrong-clock bills', (SELECT string_agg(date || '=' || "totalAmount"::text, ',' ORDER BY id) FROM public.sales
     WHERE id IN (k || 'B6', k || 'B8')), '1970-01-01=70.00,2099-06-15T10:00:00.000Z=80.00');
  r := pg_temp.try_sql(format($q$SELECT public.edit_sale(p_id => %L, p_items => '[]'::jsonb, p_total_amount => 70, p_payment_method => 'CASH',
    p_payment_status => 'PAID', p_paid_amount => 70, p_date => '1970-01-02', p_shop_id => NULL, p_user_id => %L::uuid, p_tenant_id => %L::uuid)$q$, k || 'B6', u, t));
  PERFORM pg_temp.eqt('c 1970 bill moved a day refused', r, SENT);
  ok := ok || 'c: edit_sale refuses a bad date (bill byte-identical); NULL keeps; a good date saves; moving to 1999-12-31 or past a year ahead refused (byte-identical); the 1970 and 2099 bills edit as before with their date left alone'::text;

  -- d
  r := pg_temp.try_sql(format($q$UPDATE public.sales SET date = '0000-01-01' WHERE id = %L$q$, k || 'B2'));
  PERFORM pg_temp.eqt('d direct bad date', r, SENT);
  r := pg_temp.try_sql(format($q$UPDATE public.sales SET "paidAmount" = 150, "totalAmount" = 150, "lastPaymentDate" = '2026-13-01' WHERE id = %L$q$, k || 'B2'));
  PERFORM pg_temp.eqt('d bad lastPaymentDate', r, SENT);
  PERFORM pg_temp.eqt('d old real date posts', pg_temp.try_sql(format($q$UPDATE public.sales SET date = '1995-03-01' WHERE id = %L$q$, k || 'B2')), NULL);
  PERFORM pg_temp.eqt('d old date booked', (SELECT string_agg(date::text, ',') FROM public.account_transactions WHERE ref_id = k || 'B2'), '1995-03-01');
  ok := ok || 'd: the ledger trigger refuses a bad date or lastPaymentDate with the sentence; an old real date still posts on its day'::text;

  -- e
  PERFORM set_config('app.restoring', 'on', true);
  INSERT INTO public.sales (id, tenant_id, date, "totalAmount", "paidAmount", "paymentMethod", "paymentStatus", items)
  VALUES (k || 'E', t, '0000-01-01', 50, 50, 'CASH', 'PAID', '[]'::jsonb);
  PERFORM set_config('app.restoring', '', true);
  PERFORM pg_temp.eqt('e restored as saved', (SELECT date FROM public.sales WHERE id = k || 'E'), '0000-01-01');
  ok := ok || 'e: a restore puts back a bill dated 0000-01-01 (trigger stands aside, as before)'::text;

  -- f
  PERFORM pg_temp.eqt('f one of each', (SELECT string_agg(proname || ':' || n, ',' ORDER BY proname) FROM
     (SELECT proname, count(*) n FROM pg_proc WHERE pronamespace = 'public'::regnamespace
       AND proname IN ('process_sale', 'edit_sale', 'post_sale_to_ledger', '_bill_date_checked') GROUP BY 1) x),
     '_bill_date_checked:1,edit_sale:1,post_sale_to_ledger:1,process_sale:1');
  ok := ok || 'f: no overloads'::text;

  RAISE EXCEPTION 'ALL OK (rolled back): %', array_to_string(ok, ' | ');
END
$t$;
