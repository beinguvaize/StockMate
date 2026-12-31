-- ==============================================================
-- A client's credit bill holding the client's money is not made cash (20270235)
-- ==============================================================
-- One DO block ending in RAISE EXCEPTION: always rolls back. DEV only.
-- Works whether edit_sale returns void or jsonb, with or without 20270233 /
-- 20270234. Every edit that saves is sent twice: the second must change
-- nothing in the shop. Figures are made up.
--   a  counter money (CP-<bill>) -> CASH: refused, names CP-<bill>, nothing changed
--   b  counter money + a new receipt -> UPI: refused, names the counter money only
--   c  an older unallocated receipt spread on the bill -> CASH: refused, names the receipt
--   i  F4: K1 credit 500 older unpaid, K2 credit 1000 with 300 at the counter
--      (CP-K2's money sits on K1 by age; K2 shows paid 0): K2 -> CASH paid 300
--      refused, names CP-K2. F5: K1 -> CASH refused, names CP-K2 as another
--      bill's counter money. Shop unchanged by both.
--   d  an unpaid credit bill -> CASH: saves, as before
--   e  a credit bill of no client, paid at the counter -> CASH: saves, as before
--   f  credit -> credit: saves, as before
--   g  the counter payment deleted (delete_client_payment), then -> CASH with
--      paid 200: saves; one sale row for the 200, the payment row gone
--   h  paid made only of a new (allocated) receipt -> CASH: saves

CREATE OR REPLACE FUNCTION pg_temp.eqt(p_label text, p_got text, p_want text) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  IF p_got IS DISTINCT FROM p_want THEN
    RAISE EXCEPTION 'FAIL %: got % want %', p_label, p_got, p_want;
  END IF;
END $$;

CREATE OR REPLACE FUNCTION pg_temp.st(p_id text) RETURNS text
LANGUAGE sql AS $$
  SELECT format('%s %s %s %s %s | %s', "totalAmount"::numeric(12,2), "paidAmount"::numeric(12,2),
           COALESCE(receipt_paid, 0)::numeric(12,2), "paymentMethod", "paymentStatus",
           (SELECT COALESCE(string_agg(format('%s %s %s', direction, amount::numeric(12,2), note), ' ; '
                     ORDER BY note, direction, amount), '-')
              FROM public.account_transactions WHERE ref_type = 'SALE' AND ref_id = p_id))
    FROM public.sales WHERE id = p_id
$$;

CREATE OR REPLACE FUNCTION pg_temp.owed(p_client text) RETURNS text
LANGUAGE sql AS $$ SELECT COALESCE(outstanding_balance, 0)::numeric(12,2)::text FROM public.clients WHERE id = p_client $$;

CREATE OR REPLACE FUNCTION pg_temp.fp(p_tenant uuid) RETURNS text
LANGUAGE sql AS $$
  SELECT concat_ws(' || ',
    (SELECT string_agg(format('%s %s/%s/%s %s %s', id, "totalAmount"::numeric(12,2), "paidAmount"::numeric(12,2),
              COALESCE(receipt_paid, 0)::numeric(12,2), "paymentStatus", "paymentMethod"), ', ' ORDER BY id)
       FROM public.sales WHERE tenant_id = p_tenant),
    (SELECT string_agg(format('%s %s %s %s %s %s', ref_type, ref_id, direction, amount::numeric(12,2), mode, note), ', '
              ORDER BY ref_type, ref_id, note, direction, amount)
       FROM public.account_transactions WHERE tenant_id = p_tenant),
    (SELECT string_agg(format('%s %s', id, allocated_to), ', ' ORDER BY id)
       FROM public.client_payments WHERE tenant_id = p_tenant AND deleted_at IS NULL),
    (SELECT string_agg(format('%s %s', id, COALESCE(outstanding_balance, 0)::numeric(12,2)), ', ' ORDER BY id)
       FROM public.clients WHERE tenant_id = p_tenant))
$$;

-- 'ok' (sent twice, the second changed nothing) or the refusal.
CREATE OR REPLACE FUNCTION pg_temp.ed(p_id text, p_total numeric, p_paid numeric, p_method text, p_shop text,
                                      p_user uuid, p_tenant uuid) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE v_state text; v_msg text; v_hint text; f1 text; f2 text;
BEGIN
  PERFORM public.edit_sale(p_id => p_id, p_items => '[]'::jsonb, p_total_amount => p_total, p_payment_method => p_method,
    p_payment_status => 'PAID', p_paid_amount => p_paid, p_date => '2026-12-10', p_shop_id => p_shop,
    p_user_id => p_user, p_tenant_id => p_tenant);
  f1 := pg_temp.fp(p_tenant);
  PERFORM public.edit_sale(p_id => p_id, p_items => '[]'::jsonb, p_total_amount => p_total, p_payment_method => p_method,
    p_payment_status => 'PAID', p_paid_amount => p_paid, p_date => '2026-12-10', p_shop_id => p_shop,
    p_user_id => p_user, p_tenant_id => p_tenant);
  f2 := pg_temp.fp(p_tenant);
  IF f1 IS DISTINCT FROM f2 THEN
    RAISE EXCEPTION 'FAIL not idempotent %: % | %', p_id, f1, f2;
  END IF;
  RETURN 'ok';
EXCEPTION WHEN OTHERS THEN
  GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE, v_msg = MESSAGE_TEXT, v_hint = PG_EXCEPTION_HINT;
  IF v_msg LIKE 'FAIL%' THEN RAISE; END IF;
  RETURN format('%s|%s|%s', v_state, v_hint, v_msg);
END $$;

DO $t$
DECLARE
  tag text := substr(md5(random()::text), 1, 6);
  t uuid := gen_random_uuid(); u uuid := gen_random_uuid(); k text; ok text[] := '{}'; was text; wasfp text;
  msg200 text;
BEGIN
  k := 'CM' || tag || '-';
  INSERT INTO public.tenants (id, name, slug) VALUES (t, 'client money test ' || tag, 'cm-test-' || tag);
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (u::text, 'test owner', t, ARRAY['OWNER']);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', u, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', u::text, true);
  INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance, is_default) VALUES
    (k || 'CASH', t, 'Cash', 'CASH', 0, true), (k || 'UPI', t, 'UPI', 'UPI', 0, true);
  INSERT INTO public.clients (id, tenant_id, name) VALUES
    (k || 'C1', t, 'client one'), (k || 'C2', t, 'client two'), (k || 'C3', t, 'client three'),
    (k || 'C4', t, 'client four'), (k || 'C5', t, 'client five'), (k || 'C6', t, 'client six');
  msg200 := 'P0001|CLIENT_MONEY_ON_BILL|' || chr(8377) || '200.00 was taken at the counter for this bill and is recorded as a payment from '
            || 'client one (CP-' || k || 'A). Delete that payment on the client''s page first, then make it a cash bill.';

  -- a: counter money
  PERFORM public.process_sale(p_id => k || 'A', p_shop_id => k || 'C1', p_items => '[]'::jsonb, p_total_amount => 1000,
    p_payment_method => 'CREDIT', p_payment_status => 'PARTIAL', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 200);
  was := pg_temp.st(k || 'A') || ' owed ' || pg_temp.owed(k || 'C1'); wasfp := pg_temp.fp(t);
  PERFORM pg_temp.eqt('a0', was, '1000.00 200.00 0.00 CREDIT PARTIAL | - owed 800.00');
  PERFORM pg_temp.eqt('a counter money', pg_temp.ed(k || 'A', 1000, 200, 'CASH', k || 'C1', u, t), msg200);
  PERFORM pg_temp.eqt('a nothing changed', pg_temp.fp(t), wasfp);
  ok := ok || 'a: credit bill with 200 paid at the counter (CP-<bill>) -> CASH refused (CLIENT_MONEY_ON_BILL); shop unchanged'::text;

  -- b: counter money + a new receipt -> UPI
  PERFORM public.process_sale(p_id => k || 'B', p_shop_id => k || 'C2', p_items => '[]'::jsonb, p_total_amount => 1000,
    p_payment_method => 'CREDIT', p_payment_status => 'PARTIAL', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 200);
  PERFORM public.settle_client_payment(p_id => k || 'PB', p_tenant_id => t, p_client_id => k || 'C2', p_amount => 300,
    p_date => '2026-12-11', p_method => 'CASH', p_notes => NULL, p_recorded_by => u::text, p_bills => ARRAY[k || 'B']);
  PERFORM pg_temp.eqt('b0', pg_temp.st(k || 'B'), '1000.00 500.00 300.00 CREDIT PARTIAL | -');
  PERFORM pg_temp.eqt('b counter + receipt', pg_temp.ed(k || 'B', 1000, 500, 'UPI', k || 'C2', u, t),
    replace(replace(msg200, 'client one', 'client two'), k || 'A)', k || 'B)'));
  ok := ok || 'b: 200 counter + 300 receipt -> UPI refused, names the 200 only'::text;

  -- c: an older unallocated receipt (before 20270132) spread on the bill by age
  PERFORM public.process_sale(p_id => k || 'C', p_shop_id => k || 'C3', p_items => '[]'::jsonb, p_total_amount => 1000,
    p_payment_method => 'CREDIT', p_payment_status => 'UNPAID', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 0);
  INSERT INTO public.client_payments (id, tenant_id, client_id, amount, date, payment_method, notes, recorded_by)
  VALUES (k || 'OLD', t, k || 'C3', 400, '2026-12-11', 'CASH', 'old receipt', u::text);
  PERFORM pg_temp.eqt('c0', pg_temp.st(k || 'C'), '1000.00 400.00 0.00 CREDIT PARTIAL | -');
  PERFORM pg_temp.eqt('c older receipt', pg_temp.ed(k || 'C', 1000, 400, 'CASH', k || 'C3', u, t),
    'P0001|CLIENT_MONEY_ON_BILL|' || chr(8377) || '400.00 on this credit bill is client three''s money from another payment: a receipt.'
    || ' It sits here because this is the oldest open credit bill. A cash bill cannot hold it: keep it a credit bill, or delete that payment ('
    || k || 'OLD) on the client''s page first.');
  ok := ok || 'c: an older unallocated receipt of 400 on the bill -> CASH refused'::text;

  -- d: unpaid credit -> cash; f: credit -> credit
  PERFORM public.process_sale(p_id => k || 'D', p_shop_id => k || 'C4', p_items => '[]'::jsonb, p_total_amount => 500,
    p_payment_method => 'CREDIT', p_payment_status => 'UNPAID', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 0);
  PERFORM pg_temp.eqt('f credit to credit', pg_temp.ed(k || 'D', 450, 0, 'CREDIT', k || 'C4', u, t) || ' | ' || pg_temp.st(k || 'D'),
    'ok | 450.00 0.00 0.00 CREDIT UNPAID | -');
  PERFORM pg_temp.eqt('d unpaid credit to cash', pg_temp.ed(k || 'D', 450, 0, 'CASH', k || 'C4', u, t) || ' | ' || pg_temp.st(k || 'D'),
    'ok | 450.00 0.00 0.00 CASH UNPAID | -');
  ok := ok || 'd/f: credit -> credit and an unpaid credit bill -> CASH save as before (each sent twice, no change)'::text;

  -- e: a credit bill of no client, paid 100 at the counter -> cash
  PERFORM public.process_sale(p_id => k || 'E', p_shop_id => NULL, p_items => '[]'::jsonb, p_total_amount => 300,
    p_payment_method => 'CREDIT', p_payment_status => 'PARTIAL', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 100);
  PERFORM pg_temp.eqt('e walk-in credit to cash', pg_temp.ed(k || 'E', 300, 100, 'CASH', NULL, u, t) || ' | ' || pg_temp.st(k || 'E'),
    'ok | 300.00 100.00 0.00 CASH PARTIAL | IN 100.00 POS sale (edited)');
  ok := ok || 'e: credit bill of no client, 100 at the counter (no payment row) -> CASH saves, the 100 is booked once as a sale row'::text;

  -- g: delete the counter payment, then switch
  PERFORM public.delete_client_payment(t, 'CP-' || k || 'A');
  PERFORM pg_temp.eqt('g0 payment gone', pg_temp.st(k || 'A') || ' | payment rows ' ||
      (SELECT count(*)::text FROM public.account_transactions WHERE tenant_id = t AND ref_id = 'CP-' || k || 'A'),
    '1000.00 0.00 0.00 CREDIT UNPAID | - | payment rows 0');
  PERFORM pg_temp.eqt('g switch', pg_temp.ed(k || 'A', 1000, 200, 'CASH', k || 'C1', u, t) || ' | ' || pg_temp.st(k || 'A') || ' owed ' || pg_temp.owed(k || 'C1'),
    'ok | 1000.00 200.00 0.00 CASH PARTIAL | IN 200.00 POS sale (edited) owed 800.00');
  ok := ok || 'g: delete_client_payment on CP-<bill> (cash row goes), then -> CASH paid 200: one sale row of 200, owed 800'::text;

  -- h: paid made only of a new receipt
  PERFORM public.process_sale(p_id => k || 'H', p_shop_id => k || 'C6', p_items => '[]'::jsonb, p_total_amount => 600,
    p_payment_method => 'CREDIT', p_payment_status => 'UNPAID', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 0);
  PERFORM public.settle_client_payment(p_id => k || 'PH', p_tenant_id => t, p_client_id => k || 'C6', p_amount => 250,
    p_date => '2026-12-11', p_method => 'CASH', p_notes => NULL, p_recorded_by => u::text, p_bills => ARRAY[k || 'H']);
  PERFORM pg_temp.eqt('h receipt only to cash', split_part(pg_temp.ed(k || 'H', 600, 250, 'CASH', k || 'C6', u, t), '|', 1)
      || ' | ' || pg_temp.st(k || 'H') || ' owed ' || pg_temp.owed(k || 'C6'),
    'ok | 600.00 250.00 250.00 CASH PARTIAL | - owed 350.00');
  ok := ok || 'h: paid only from a new receipt (receipt_paid 250) -> CASH saves; no sale row, owed 350'::text;

  -- i: F4 / F5. K1 older unpaid credit 500; K2 credit 1000 with 300 at the counter.
  INSERT INTO public.clients (id, tenant_id, name) VALUES (k || 'C7', t, 'client seven');
  PERFORM public.process_sale(p_id => k || 'K1', p_shop_id => k || 'C7', p_items => '[]'::jsonb, p_total_amount => 500,
    p_payment_method => 'CREDIT', p_payment_status => 'UNPAID', p_date => '2026-12-09', p_user_id => u, p_tenant_id => t, p_paid_amount => 0);
  PERFORM public.process_sale(p_id => k || 'K2', p_shop_id => k || 'C7', p_items => '[]'::jsonb, p_total_amount => 1000,
    p_payment_method => 'CREDIT', p_payment_status => 'PARTIAL', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 300);
  was := pg_temp.st(k || 'K1') || ' / ' || pg_temp.st(k || 'K2') || ' owed ' || pg_temp.owed(k || 'C7'); wasfp := pg_temp.fp(t);
  PERFORM pg_temp.eqt('i0 spread by age', was,
    '500.00 300.00 0.00 CREDIT PARTIAL | - / 1000.00 0.00 0.00 CREDIT UNPAID | - owed 1200.00');
  PERFORM pg_temp.eqt('i F4 K2 to cash', pg_temp.ed(k || 'K2', 1000, 300, 'CASH', k || 'C7', u, t),
    'P0001|CLIENT_MONEY_ON_BILL|' || chr(8377) || '300.00 was taken at the counter for this bill and is recorded as a payment from '
    || 'client seven (CP-' || k || 'K2). Delete that payment on the client''s page first, then make it a cash bill.');
  PERFORM pg_temp.eqt('i F4 K2 to cash, paid 0', split_part(pg_temp.ed(k || 'K2', 1000, 0, 'CASH', k || 'C7', u, t), '|', 2), 'CLIENT_MONEY_ON_BILL');
  PERFORM pg_temp.eqt('i F5 K1 to cash', pg_temp.ed(k || 'K1', 500, 300, 'CASH', k || 'C7', u, t),
    'P0001|CLIENT_MONEY_ON_BILL|' || chr(8377) || '300.00 on this credit bill is client seven''s money from another payment: paid at the counter for bill '
    || COALESCE((SELECT bill_no::text FROM public.sales WHERE id = k || 'K2'), k || 'K2')
    || '. It sits here because this is the oldest open credit bill. A cash bill cannot hold it: keep it a credit bill, or delete that payment (CP-'
    || k || 'K2) on the client''s page first.');
  PERFORM pg_temp.eqt('i nothing changed', pg_temp.fp(t), wasfp);
  -- F5 way out: delete CP-K2 on the client's page, then K1 switches (paid 0, no money left on it)
  PERFORM public.delete_client_payment(t, 'CP-' || k || 'K2');
  PERFORM pg_temp.eqt('i F5 after delete', pg_temp.ed(k || 'K1', 500, 0, 'CASH', k || 'C7', u, t) || ' | ' || pg_temp.st(k || 'K1')
      || ' owed ' || pg_temp.owed(k || 'C7'), 'ok | 500.00 0.00 0.00 CASH UNPAID | - owed 1500.00');
  ok := ok || 'i: F4 K2 (300 at the counter, money on K1 by age, K2 shows 0) -> CASH refused naming CP-K2 (paid 300 and paid 0); F5 K1 -> CASH refused naming K2''s counter money and the way out; shop unchanged; after deleting CP-K2, K1 -> CASH saves (paid 0, owed 1500)'::text;

  RAISE EXCEPTION 'ALL OK (rolled back): %', array_to_string(ok, E'\n  ');
END
$t$;
