-- confirm_upi_sale(p_id, p_amount), 20270313. Run by confirm_upi_sale_amount_local.sh on a
-- throwaway database. One DO block that ends in RAISE: nothing stays.
CREATE FUNCTION pg_temp.is(what text, got text, want text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF got IS DISTINCT FROM want THEN RAISE EXCEPTION E'FAIL %:\n got  %\n want %', what, got, want; END IF; END $$;

CREATE FUNCTION pg_temp.refused(what text, call text, code text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE v text := 'nothing';
BEGIN
  BEGIN EXECUTE call; EXCEPTION WHEN OTHERS THEN v := SQLSTATE; END;
  PERFORM pg_temp.is(what, v, code);
END $$;

CREATE FUNCTION pg_temp.as_user(u uuid) RETURNS void LANGUAGE sql AS $$
  SELECT set_config('request.jwt.claims', jsonb_build_object('sub', u, 'role', 'authenticated')::text, true),
         set_config('request.jwt.claim.sub', u::text, true), set_config('request.jwt.claim.role', 'authenticated', true) $$;

-- a shop with one product, and a client who paid `advance` before
CREATE FUNCTION pg_temp.shop(advance numeric) RETURNS TABLE (t uuid, u uuid, k text) LANGUAGE plpgsql AS $$
BEGIN
  t := gen_random_uuid(); u := gen_random_uuid(); k := 'T' || substr(t::text, 1, 8);
  INSERT INTO public.tenants (id, name, plan, status) VALUES (t, 'x', 'PRO', 'ACTIVE');
  INSERT INTO public.gl_accounts (tenant_id, code, name, type, category, normal_balance)
  SELECT t, c, c, y, y, b FROM (VALUES ('1000', 'ASSET', 'DEBIT'), ('1100', 'ASSET', 'DEBIT'), ('1200', 'ASSET', 'DEBIT'), ('1300', 'ASSET', 'DEBIT'),
    ('2000', 'LIABILITY', 'CREDIT'), ('2200', 'LIABILITY', 'CREDIT'), ('4000', 'REVENUE', 'CREDIT'), ('5000', 'EXPENSE', 'DEBIT')) a(c, y, b);
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (u::text, 'owner', t, ARRAY['OWNER']);
  INSERT INTO public.business_profile (id, tenant_id, tax_mode) VALUES (k || 'BP', t, 'NONE');
  INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance, is_default) VALUES (k || 'C', t, 'Cash', 'CASH', 0, true), (k || 'U', t, 'UPI', 'UPI', 0, false);
  INSERT INTO public.inventory_locations (id, tenant_id, name, type) VALUES (gen_random_uuid(), t, 'W', 'WAREHOUSE');
  INSERT INTO public.products (id, tenant_id, name, "costPrice", "sellingPrice") VALUES (k || 'P', t, 'p', 5, 10);
  INSERT INTO public.inventory_balances (location_id, product_id, quantity, tenant_id) SELECT id, k || 'P', 100, t FROM public.inventory_locations l WHERE l.tenant_id = shop.t;
  INSERT INTO public.clients (id, tenant_id, name) VALUES (k || 'CL', t, 'one');
  PERFORM pg_temp.as_user(u);
  IF advance > 0 THEN PERFORM public.settle_client_payment(k || 'ADV', t, k || 'CL', advance, '2026-12-01', 'CASH'); END IF;
  RETURN NEXT;
END $$;

-- the bill of 114.7487 as the phone saves it: waiting (paid NULL), or with the money at once (933)
CREATE FUNCTION pg_temp.bill(t uuid, u uuid, k text, id text, walkin boolean, paid numeric, method text DEFAULT 'UPI') RETURNS text LANGUAGE plpgsql AS $$
BEGIN
  PERFORM public.process_sale(p_id => id, p_shop_id => CASE WHEN NOT walkin THEN k || 'CL' END,
    p_items => jsonb_build_array(jsonb_build_object('id', k || 'P', 'quantity', 2, 'name', 'p', 'rate', 57.37435, 'taxRate', 0)),
    p_total_amount => 114.7487, p_payment_method => method, p_payment_status => 'PENDING', p_date => '2026-12-10', p_user_id => u,
    p_tenant_id => t, p_source_app => 'MOBILE', p_paid_amount => paid);
  RETURN id;
END $$;

-- bill, cash book, what the client owes, invoice, books
CREATE FUNCTION pg_temp.state(id_ text) RETURNS text LANGUAGE sql AS $$
  SELECT concat_ws(' | ', s."paymentStatus" || ' ' || round(s."paidAmount", 2) || ' receipts ' || round(COALESCE(s.receipt_paid, 0), 2),
    'cash ' || COALESCE((SELECT string_agg(concat_ws(' ', a.date, a.mode, round(a.amount, 2)), ', ' ORDER BY a.date, a.amount) FROM public.account_transactions a
                          WHERE a.ref_type = 'SALE' AND a.ref_id = s.id AND a.tenant_id = s.tenant_id), 'none'),
    'owes ' || (SELECT round(c.outstanding_balance, 2) FROM public.clients c WHERE c.id = s."shopId"),
    'invoice ' || (SELECT i.payment_status || ' ' || round(i.paid_amount, 2) FROM public.invoices i WHERE i.id = 'INV-' || s.id),
    'books ' || (SELECT string_agg(z, ' ' ORDER BY z) FROM (SELECT a.code || ':' || round(sum(l.debit - l.credit), 2) z FROM public.gl_lines l
        JOIN public.gl_accounts a ON a.id = l.account_id WHERE l.tenant_id = s.tenant_id AND a.code IN ('1000', '1100') GROUP BY a.code) q))
    FROM public.sales s WHERE s.id = id_ $$;

DO $t$
DECLARE s record; o record; b text; r jsonb; was text; amt numeric; want text; n int := 0;
BEGIN
  -- 1 What arrived, whole or part, with or without an advance. want: bill | cash | client | invoice | books
  FOR s IN SELECT * FROM (VALUES
      (true,    0, NULL,  'PAID 114.75 receipts 0.00 | cash 2026-12-10 UPI 114.75 | books 1000:114.75 1100:0.00'),
      (true,    0, 40,    'PARTIAL 40.00 receipts 0.00 | cash 2026-12-10 UPI 40.00 | books 1000:40.00 1100:74.75'),
      (true,    0, 500,   'PAID 114.75 receipts 0.00 | cash 2026-12-10 UPI 114.75 | books 1000:114.75 1100:0.00'),
      (true,    0, 40.126,'PARTIAL 40.13 receipts 0.00 | cash 2026-12-10 UPI 40.13 | books 1000:40.13 1100:74.62'),
      (false,   0, NULL,  'PAID 114.75 receipts 0.00 | cash 2026-12-10 UPI 114.75 | owes 0.00 | invoice PAID 114.75 | books 1000:114.75 1100:0.00'),
      (false,   0, 40,    'PARTIAL 40.00 receipts 0.00 | cash 2026-12-10 UPI 40.00 | owes 74.75 | invoice PARTIAL 40.00 | books 1000:40.00 1100:74.75'),
      -- the advance is left alone, or used only for what is still open
      (false, 100, NULL,  'PAID 114.75 receipts 0.00 | cash 2026-12-10 UPI 114.75 | owes -100.00 | invoice PAID 114.75 | books 1000:214.75 1100:-100.00'),
      (false, 100, 114.75,'PAID 114.75 receipts 0.00 | cash 2026-12-10 UPI 114.75 | owes -100.00 | invoice PAID 114.75 | books 1000:214.75 1100:-100.00'),
      (false, 100, 40,    'PAID 114.75 receipts 74.75 | cash 2026-12-10 UPI 40.00 | owes -25.25 | invoice PAID 114.75 | books 1000:140.00 1100:-25.25'),
      (false,  30, 40,    'PARTIAL 70.00 receipts 30.00 | cash 2026-12-10 UPI 40.00 | owes 44.75 | invoice PARTIAL 70.00 | books 1000:70.00 1100:44.75'),
      -- an advance that had paid the whole bill
      (false, 200, NULL,  'PAID 114.75 receipts 0.00 | cash 2026-12-10 UPI 114.75 | owes -200.00 | invoice PAID 114.75 | books 1000:314.75 1100:-200.00')
    ) v(walkin, advance, amount, want) LOOP
    SELECT * INTO o FROM pg_temp.shop(s.advance);
    b := pg_temp.bill(o.t, o.u, o.k, o.k || 'S', s.walkin, NULL);
    r := public.confirm_upi_sale(b, s.amount);
    PERFORM pg_temp.is(format('1 advance %s, %s arrived', s.advance, COALESCE(s.amount::text, 'all')), pg_temp.state(b), s.want);
    -- 2 a resend writes nothing, with another amount too
    PERFORM pg_temp.is('2 resend', (r ->> 'changed') || (public.confirm_upi_sale(b, 114.75) ->> 'changed') || (public.confirm_upi_sale(b) ->> 'changed'), 'truefalsefalse');
    PERFORM pg_temp.is('2 after a resend', pg_temp.state(b), s.want);
    -- 3 the same as a bill sent with the money (933), but for the invoice of a part paid by receipts, which today lags
    IF s.amount IS NOT NULL THEN
      SELECT * INTO o FROM pg_temp.shop(s.advance);
      want := pg_temp.state(pg_temp.bill(o.t, o.u, o.k, o.k || 'S', s.walkin, s.amount));
      PERFORM pg_temp.is('3 as sent at once', regexp_replace(s.want, 'invoice [^|]*\| ', ''), regexp_replace(want, 'invoice [^|]*\| ', ''));
    END IF;
    n := n + 1;
  END LOOP;

  -- 4 money collected on the bill before the confirm keeps its row, day and method; 40 more is 90
  SELECT * INTO o FROM pg_temp.shop(0);
  b := pg_temp.bill(o.t, o.u, o.k, o.k || 'S', true, NULL);
  PERFORM public.settle_sale_payment(p_sale_id => b, p_amount => 50, p_tenant_id => o.t, p_method => 'CASH', p_date => '2026-12-11');
  PERFORM public.confirm_upi_sale(b, 40);
  PERFORM pg_temp.is('4 collected first', split_part(pg_temp.state(b), ' | books', 1), 'PARTIAL 90.00 receipts 0.00 | cash 2026-12-10 UPI 40.00, 2026-12-11 CASH 50.00');
  -- ... and after it
  b := pg_temp.bill(o.t, o.u, o.k, o.k || 'S2', true, NULL);
  PERFORM public.confirm_upi_sale(b, 40);
  PERFORM public.settle_sale_payment(p_sale_id => b, p_amount => 50, p_tenant_id => o.t, p_method => 'CASH', p_date => '2026-12-11');
  PERFORM public.confirm_upi_sale(b, 40);
  PERFORM pg_temp.is('4 collected after, then a resend', split_part(pg_temp.state(b), ' | books', 1), 'PARTIAL 90.00 receipts 0.00 | cash 2026-12-10 UPI 40.00, 2026-12-11 CASH 50.00');

  -- 5 the advance gives way to the newest bill only as far as it must: another open bill gets it
  SELECT * INTO o FROM pg_temp.shop(100);
  b := pg_temp.bill(o.t, o.u, o.k, o.k || 'S', false, NULL);
  PERFORM pg_temp.bill(o.t, o.u, o.k, o.k || 'S2', false, NULL);
  PERFORM public.confirm_upi_sale(b);
  PERFORM pg_temp.is('5 first bill', split_part(pg_temp.state(b), ' | owes', 1), 'PAID 114.75 receipts 0.00 | cash 2026-12-10 UPI 114.75');
  PERFORM pg_temp.is('5 the other bill', split_part(pg_temp.state(o.k || 'S2'), ' | invoice', 1), 'PARTIAL 100.00 receipts 100.00 | cash none | owes 14.75');

  -- 6 refused, and nothing written
  SELECT * INTO o FROM pg_temp.shop(0);
  b := pg_temp.bill(o.t, o.u, o.k, o.k || 'S', true, NULL); PERFORM pg_temp.bill(o.t, o.u, o.k, o.k || 'C', true, 0, 'CASH'); was := pg_temp.state(b);
  FOREACH amt IN ARRAY ARRAY[0, -5, 0.004, 'NaN', 'Infinity']::numeric[] LOOP
    PERFORM pg_temp.refused('6 amount ' || amt, format('SELECT public.confirm_upi_sale(%L, %L)', b, amt), '22023');
  END LOOP;
  PERFORM pg_temp.refused('6 no id', 'SELECT public.confirm_upi_sale('''', 1)', '22023');
  PERFORM pg_temp.refused('6 no such bill', 'SELECT public.confirm_upi_sale(''nope'', 1)', 'P0002');
  PERFORM pg_temp.refused('6 a cash bill', format('SELECT public.confirm_upi_sale(%L)', o.k || 'C'), '22023');
  SELECT * INTO s FROM pg_temp.shop(0);
  PERFORM pg_temp.refused('6 another shop', format('SELECT public.confirm_upi_sale(%L)', b), 'P0002');
  PERFORM pg_temp.as_user(o.u);
  PERFORM pg_temp.is('6 nothing written', pg_temp.state(b), was);
  PERFORM public.void_sale(b, 'x', o.u);
  PERFORM pg_temp.refused('6 a voided bill', format('SELECT public.confirm_upi_sale(%L, 40)', b), '22023');

  -- 7 confirmed, then voided: the resend is no error and brings nothing back
  b := pg_temp.bill(o.t, o.u, o.k, o.k || 'S3', true, NULL);
  PERFORM public.confirm_upi_sale(b, 40); PERFORM public.void_sale(b, 'x', o.u); was := pg_temp.state(b);
  PERFORM pg_temp.is('7 resend after a void', (public.confirm_upi_sale(b, 40) ->> 'changed') || (pg_temp.state(b) = was)::text, 'falsetrue');

  -- 9 the office took it first with "Record payment" (a receipt that names the bill): counted once
  SELECT * INTO o FROM pg_temp.shop(0);
  b := pg_temp.bill(o.t, o.u, o.k, o.k || 'S', false, NULL);
  PERFORM public.settle_sale_payment(b, 114.75, o.t, 'UPI', '2026-12-11', 'o1'); was := pg_temp.state(b);
  PERFORM public.confirm_upi_sale(b, 114.75);
  PERFORM pg_temp.is('9 settled in full by the office', pg_temp.state(b), was);
  PERFORM pg_temp.is('9 money taken in all', (SELECT sum(amount)::numeric(9, 2)::text FROM public.account_transactions WHERE tenant_id = o.t), '114.75');
  -- ... part of it: 50 there, 40 here is 90, and the whole bill adds only what is left
  FOR s IN SELECT * FROM (VALUES (0, 40, 'PARTIAL 90.00 receipts 50.00 | cash 2026-12-10 UPI 40.00 | owes 24.75 | invoice PARTIAL 90.00 | books 1000:90.00 1100:24.75'),
                                 (0, NULL, 'PAID 114.75 receipts 50.00 | cash 2026-12-10 UPI 64.75 | owes 0.00 | invoice PAID 114.75 | books 1000:114.75 1100:0.00'),
      -- a general advance of 30 still gives way, the named 50 does not
                                 (30, NULL, 'PAID 114.75 receipts 50.00 | cash 2026-12-10 UPI 64.75 | owes -30.00 | invoice PAID 114.75 | books 1000:144.75 1100:-30.00')) v(adv, amount, want) LOOP
    SELECT * INTO o FROM pg_temp.shop(s.adv);
    b := pg_temp.bill(o.t, o.u, o.k, o.k || 'S', false, NULL);
    PERFORM public.settle_sale_payment(b, 50, o.t, 'CASH', '2026-12-11', 'o1');
    PERFORM public.confirm_upi_sale(b, s.amount);
    PERFORM pg_temp.is(format('9 advance %s, office 50, then %s', s.adv, COALESCE(s.amount::text, 'all')), pg_temp.state(b), s.want);
  END LOOP;
  -- ... and a bill ticked on Collect payment
  SELECT * INTO o FROM pg_temp.shop(0);
  b := pg_temp.bill(o.t, o.u, o.k, o.k || 'S', false, NULL);
  PERFORM public.settle_client_payment(p_id => o.k || 'P', p_tenant_id => o.t, p_client_id => o.k || 'CL', p_amount => 114.75, p_date => '2026-12-11', p_method => 'CASH', p_bills => ARRAY[b]);
  was := pg_temp.state(b); PERFORM public.confirm_upi_sale(b);
  PERFORM pg_temp.is('9 ticked on Collect payment', pg_temp.state(b), was);

  -- 10 who may: the rule the apps draw by, and the question without a bill answers for the login
  FOR s IN SELECT * FROM (VALUES ('OWNER', NULL::jsonb, true), ('STAFF', NULL, true), ('SALES', NULL, true), ('DRIVER', NULL, true), ('INVENTORY', NULL, false),
      ('CUSTOM', '{"sales": {"view": true, "edit": true}}', true), ('CUSTOM', '{"sales": {"view": true, "edit": false}}', false)) v(role, perms, may) LOOP
    SELECT * INTO o FROM pg_temp.shop(0);
    o.u := gen_random_uuid();
    INSERT INTO public.users (id, name, tenant_id, roles, permissions) VALUES (o.u::text, s.role, o.t, ARRAY[s.role], COALESCE(s.perms, '{}'));
    PERFORM pg_temp.as_user(o.u);
    b := pg_temp.bill(o.t, o.u, o.k, o.k || 'S', true, NULL);
    PERFORM pg_temp.refused('10 the question, ' || s.role, 'SELECT public.confirm_upi_sale('''', 1)', CASE WHEN s.may THEN '22023' ELSE '42501' END);
    PERFORM pg_temp.refused('10 the confirm, ' || s.role, format('SELECT public.confirm_upi_sale(%L, 40)', b), CASE WHEN s.may THEN 'nothing' ELSE '42501' END);
  END LOOP;

  -- 11 taken by the office, reversed, then 40 by UPI: 40
  SELECT * INTO o FROM pg_temp.shop(0);
  b := pg_temp.bill(o.t, o.u, o.k, o.k || 'S', true, NULL);
  PERFORM public.settle_sale_payment(b, 50, o.t, 'CASH', '2026-12-11', 'o1');
  PERFORM public.reverse_sale_collection(b, NULL, 50, 'wrong bill', 'r1');
  PERFORM public.confirm_upi_sale(b, 40);
  PERFORM pg_temp.is('11 after a reversal', split_part(pg_temp.state(b), ' | cash', 1) || ' ' || (SELECT sum(CASE direction WHEN 'OUT' THEN -amount ELSE amount END)::numeric(9, 2) FROM public.account_transactions WHERE ref_id = b), 'PARTIAL 40.00 receipts 0.00 40.00');

  -- 12 done, but its cash row is not there: sent again, the row is posted, once, and nothing else moves
  FOR s IN SELECT * FROM (VALUES (true, 0, 40), (true, 50, 40), (false, 0, NULL), (false, 100, 40)) v(walkin, other, amount) LOOP
    SELECT * INTO o FROM pg_temp.shop(CASE WHEN s.walkin THEN 0 ELSE s.other END);
    b := pg_temp.bill(o.t, o.u, o.k, o.k || 'S', s.walkin, NULL);
    IF s.walkin AND s.other > 0 THEN PERFORM public.settle_sale_payment(b, s.other, o.t, 'CASH', '2026-12-11', 'o1'); END IF;
    PERFORM public.confirm_upi_sale(b, s.amount); was := pg_temp.state(b);
    DELETE FROM public.account_transactions WHERE ref_type = 'SALE' AND ref_id = b AND note IS DISTINCT FROM 'Collection on sale';
    PERFORM pg_temp.is('12 it is gone', (pg_temp.state(b) = was)::text, 'false');
    PERFORM pg_temp.is('12 healed, then nothing', (public.confirm_upi_sale(b, s.amount) ->> 'changed') || (pg_temp.state(b) = was)::text || (public.confirm_upi_sale(b, s.amount) ->> 'changed') || (pg_temp.state(b) = was)::text, 'truetruefalsetrue');
  END LOOP;

  -- 13 the office changed the bill to CASH: the answer says what to do
  SELECT * INTO o FROM pg_temp.shop(0);
  b := pg_temp.bill(o.t, o.u, o.k, o.k || 'S', true, NULL);
  UPDATE public.sales SET "paymentMethod" = 'CASH' WHERE id = b;
  BEGIN PERFORM public.confirm_upi_sale(b, 40); was := 'nothing'; EXCEPTION WHEN OTHERS THEN was := SQLERRM; END;
  PERFORM pg_temp.is('13 changed to CASH', (was LIKE 'This bill was changed to CASH%use Record payment%')::text, 'true');

  -- 8 one function, and the marks are off
  PERFORM pg_temp.is('8 one function', (SELECT string_agg(p.oid::regprocedure::text || ' ' || p.prosecdef || ' ' || has_function_privilege('anon', p.oid, 'EXECUTE')
    || ' ' || has_function_privilege('authenticated', p.oid, 'EXECUTE'), ';') FROM pg_proc p WHERE p.proname = 'confirm_upi_sale'), 'confirm_upi_sale(text,numeric) true false true');
  PERFORM pg_temp.is('8 marks off', COALESCE(current_setting('app.sale_edit', true), '') || COALESCE(current_setting('app.fifo_replay', true), ''), '');
  RAISE EXCEPTION 'ALL OK 13 parts, % amounts', n;
END $t$;
