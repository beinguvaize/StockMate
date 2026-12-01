-- ==============================================================
-- A return credited to a client stays in its balance (20270102)
-- ==============================================================
-- Exercises 20270102_return_credit_in_client_balance.sql through the real
-- functions and triggers. One DO block ending in RAISE EXCEPTION (ALL OK or
-- FAIL ...), so nothing persists. Builds its own throwaway shop, one client per
-- case, fresh ids per run. Run on DEV.
--
-- Balance = bills owed - unallocated payments - live return credit. For every
-- case: the stored balance AND _client_balance equal the figure; the bill's
-- paid amount / status; the client's cash-book rows; the return's journal
-- (Cr 1100 with a client, Cr 1000 without); no cash-book row for any return.
--
--   1 unpaid credit bill    2 part-paid bill      3 fully paid bill (advance)
--   4 return, then a sale   5 return, then a payment
--   6 return, then reversal 7 reversal after a later sale (the overcharge)
--   8 two partial returns   9 cash sale with a client  10 walk-in return
--  11 void a bill that has a return    12 client holding an advance
--  13 restore guard        14 drift audit: quiet on returns, loud on real drift
-- Stock / COGS are covered by return_stock_cogs_fingerprint.sql.

CREATE OR REPLACE FUNCTION pg_temp.eq(p_label text, p_got numeric, p_want numeric) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  IF p_got IS DISTINCT FROM p_want THEN RAISE EXCEPTION 'FAIL %: got % want %', p_label, p_got, p_want; END IF;
END $$;

CREATE OR REPLACE FUNCTION pg_temp.bill(p_sale text, p_paid numeric, p_status text) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE r record;
BEGIN
  SELECT "paidAmount" AS paid, "paymentStatus" AS st INTO r FROM public.sales WHERE id = p_sale;
  IF r.paid IS DISTINCT FROM p_paid OR r.st IS DISTINCT FROM p_status THEN
    RAISE EXCEPTION 'FAIL bill %: got % %, want % %', p_sale, r.paid, r.st, p_paid, p_status;
  END IF;
END $$;

-- stored balance, the definition, the client's payment cash-book total/rows
CREATE OR REPLACE FUNCTION pg_temp.bal(p_label text, p_client text, p_want numeric, p_cash numeric DEFAULT 0, p_rows int DEFAULT 0)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE v_stored numeric; v_def numeric; v_cash numeric; v_n int;
BEGIN
  SELECT outstanding_balance, public._client_balance(tenant_id, id) INTO v_stored, v_def FROM public.clients WHERE id = p_client;
  SELECT COALESCE(sum(a.amount), 0), count(*) INTO v_cash, v_n
    FROM public.account_transactions a JOIN public.client_payments p ON p.id = a.ref_id AND p.tenant_id = a.tenant_id
   WHERE a.ref_type = 'PAYMENT' AND p.client_id = p_client;
  IF v_stored IS DISTINCT FROM p_want OR v_def IS DISTINCT FROM p_want OR v_cash <> p_cash OR v_n <> p_rows THEN
    RAISE EXCEPTION 'FAIL %: stored % definition % cash % (% rows); want % cash % (% rows)',
      p_label, v_stored, v_def, v_cash, v_n, p_want, p_cash, p_rows;
  END IF;
END $$;

-- the return's journal credits the right account for the full amount
CREATE OR REPLACE FUNCTION pg_temp.rj(p_return text, p_code text, p_amount numeric) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE v text;
BEGIN
  SELECT string_agg(ga.code || ':' || l.credit, ',') INTO v
    FROM public.gl_journals g JOIN public.gl_lines l ON l.journal_id = g.id JOIN public.gl_accounts ga ON ga.id = l.account_id
   WHERE g.reference_type = 'SALE_RETURN' AND g.reference_id = p_return AND l.credit > 0 AND ga.code IN ('1000', '1100');
  IF v IS DISTINCT FROM (p_code || ':' || to_char(p_amount, 'FM999999990.00')) THEN
    RAISE EXCEPTION 'FAIL journal %: got % want %:%', p_return, v, p_code, p_amount;
  END IF;
END $$;

CREATE OR REPLACE FUNCTION pg_temp.sell(p_id text, p_client text, p_total numeric, p_method text, p_paid numeric, p_date text)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM public.process_sale(p_id => p_id, p_shop_id => p_client, p_items => '[]'::jsonb, p_total_amount => p_total,
    p_payment_method => p_method, p_payment_status => CASE WHEN p_method = 'CREDIT' THEN 'UNPAID' ELSE 'PAID' END,
    p_date => p_date, p_user_id => current_setting('rc_test.user')::uuid, p_tenant_id => current_setting('rc_test.tenant')::uuid,
    p_paid_amount => p_paid);
END $$;

CREATE OR REPLACE FUNCTION pg_temp.ret(p_id text, p_sale text, p_client text, p_amount numeric) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  PERFORM public.process_sales_return(p_id, current_setting('rc_test.tenant')::uuid, p_sale, NULL, p_client, 'rc client',
    '[]'::jsonb, p_amount, 'rc test', DATE '2026-11-10');
END $$;

CREATE OR REPLACE FUNCTION pg_temp.pay(p_id text, p_client text, p_amount numeric) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  PERFORM public.settle_client_payment(p_id, current_setting('rc_test.tenant')::uuid, p_client, p_amount, DATE '2026-11-12', 'CASH', NULL, NULL);
END $$;

DO $t$
DECLARE
  tag text := substr(md5(gen_random_uuid()::text), 1, 6);
  t uuid := gen_random_uuid(); u uuid := gen_random_uuid();
  k text; c text[] := ARRAY[]::text[]; i int; n int;
  ok text[] := ARRAY[]::text[];
BEGIN
  k := 'RCT' || tag || '-';
  PERFORM set_config('rc_test.tenant', t::text, true);
  PERFORM set_config('rc_test.user', u::text, true);
  INSERT INTO public.tenants (id, name, slug) VALUES (t, 'Return credit test ' || tag, 'rc-test-' || tag);
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (u::text, 'rc owner', t, ARRAY['OWNER']);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', u, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', u::text, true);
  INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance, is_default) VALUES (k || 'CASH', t, 'Cash', 'CASH', 0, true);
  FOR i IN 1..14 LOOP
    c := c || (k || 'C' || i);
    INSERT INTO public.clients (id, tenant_id, name) VALUES (k || 'C' || i, t, 'rc client ' || i);
  END LOOP;

  -- 1. unpaid credit bill
  PERFORM pg_temp.sell(k || 'S1', c[1], 100, 'CREDIT', NULL, '2026-11-01');
  PERFORM pg_temp.ret(k || 'R1', k || 'S1', c[1], 40);
  PERFORM pg_temp.bill(k || 'S1', 0, 'UNPAID');
  PERFORM pg_temp.bal('1', c[1], 60);
  PERFORM pg_temp.rj(k || 'R1', '1100', 40);
  ok := ok || '1: bill 100 unpaid, return 40 -> owes 60, bill 0 UNPAID, journal Cr 1100 40'::text;

  -- 2. part-paid bill
  PERFORM pg_temp.sell(k || 'S2', c[2], 100, 'CREDIT', 30, '2026-11-01');
  PERFORM pg_temp.ret(k || 'R2', k || 'S2', c[2], 40);
  PERFORM pg_temp.bill(k || 'S2', 30, 'PARTIAL');
  PERFORM pg_temp.bal('2', c[2], 30, 30, 1);
  ok := ok || '2: bill 100 paid 30, return 40 -> owes 30, bill 30 PARTIAL, cash 30'::text;

  -- 3. fully paid bill: the credit becomes an advance
  PERFORM pg_temp.sell(k || 'S3', c[3], 100, 'CREDIT', 100, '2026-11-01');
  PERFORM pg_temp.ret(k || 'R3', k || 'S3', c[3], 40);
  PERFORM pg_temp.bill(k || 'S3', 100, 'PAID');
  PERFORM pg_temp.bal('3', c[3], -40, 100, 1);
  ok := ok || '3: bill 100 paid in full, return 40 -> owes -40 (advance), bill stays PAID'::text;

  -- 4. return, then a new sale (the credit used to vanish here: 150)
  PERFORM pg_temp.sell(k || 'S4', c[1], 50, 'CREDIT', NULL, '2026-11-11');
  PERFORM pg_temp.bal('4', c[1], 110);
  ok := ok || '4: then a credit sale 50 -> owes 110 (old: 150)'::text;

  -- 5. return, then a payment
  PERFORM pg_temp.pay(k || 'P5', c[2], 20);
  PERFORM pg_temp.bill(k || 'S2', 50, 'PARTIAL');
  PERFORM pg_temp.bal('5', c[2], 10, 50, 2);
  ok := ok || '5: case 2 then a payment 20 -> bill 50 PARTIAL, owes 10 (old: 50)'::text;

  -- 6. return, then its reversal
  PERFORM pg_temp.sell(k || 'S6', c[6], 100, 'CREDIT', NULL, '2026-11-01');
  PERFORM pg_temp.ret(k || 'R6', k || 'S6', c[6], 40);
  PERFORM pg_temp.bal('6a', c[6], 60);
  PERFORM public.reverse_sales_return(k || 'R6', t);
  PERFORM pg_temp.bal('6b', c[6], 100);
  PERFORM pg_temp.eq('6 journal gone', (SELECT count(*) FROM public.gl_journals WHERE reference_type = 'SALE_RETURN' AND reference_id = k || 'R6'), 0);
  ok := ok || '6: 100, return 40 -> 60, reversed -> 100, journal gone'::text;

  -- 7. reversal after a later sale (used to charge the 40 twice: 190)
  PERFORM pg_temp.sell(k || 'S7', c[7], 100, 'CREDIT', NULL, '2026-11-01');
  PERFORM pg_temp.ret(k || 'R7', k || 'S7', c[7], 40);
  PERFORM pg_temp.sell(k || 'S7B', c[7], 50, 'CREDIT', NULL, '2026-11-11');
  PERFORM pg_temp.bal('7a', c[7], 110);
  PERFORM public.reverse_sales_return(k || 'R7', t);
  PERFORM pg_temp.bal('7b', c[7], 150);
  ok := ok || '7: 100, return 40, sale 50 -> 110; reversed -> 150 (old: 190)'::text;

  -- 8. two partial returns
  PERFORM pg_temp.sell(k || 'S8', c[8], 100, 'CREDIT', NULL, '2026-11-01');
  PERFORM pg_temp.ret(k || 'R8A', k || 'S8', c[8], 20);
  PERFORM pg_temp.ret(k || 'R8B', k || 'S8', c[8], 30);
  PERFORM pg_temp.bal('8', c[8], 50);
  ok := ok || '8: 100, returns 20 + 30 -> owes 50'::text;

  -- 9. return on a cash sale with a client: credited to the account
  PERFORM pg_temp.sell(k || 'S9', c[9], 100, 'CASH', NULL, '2026-11-01');
  PERFORM pg_temp.ret(k || 'R9', k || 'S9', c[9], 40);
  PERFORM pg_temp.bill(k || 'S9', 100, 'PAID');
  PERFORM pg_temp.bal('9', c[9], -40);
  PERFORM pg_temp.eq('9 sale cash unchanged', (SELECT sum(amount) FROM public.account_transactions WHERE ref_type = 'SALE' AND ref_id = k || 'S9'), 100);
  PERFORM pg_temp.rj(k || 'R9', '1100', 40);
  ok := ok || '9: cash sale 100 with a client, return 40 -> owes -40, sale cash row 100 untouched, Cr 1100'::text;

  -- 10. walk-in return: no client, no balance, journal credits Cash
  PERFORM pg_temp.sell(k || 'S10', NULL, 100, 'CASH', NULL, '2026-11-01');
  PERFORM pg_temp.ret(k || 'R10', k || 'S10', NULL, 40);
  PERFORM pg_temp.rj(k || 'R10', '1000', 40);
  ok := ok || '10: walk-in return 40 -> journal Cr 1000 40, no client touched'::text;

  -- 11. void a bill that has a return: the return stops counting
  PERFORM pg_temp.sell(k || 'S11', c[11], 100, 'CREDIT', NULL, '2026-11-01');
  PERFORM pg_temp.sell(k || 'S11B', c[11], 30, 'CREDIT', NULL, '2026-11-02');
  PERFORM pg_temp.ret(k || 'R11', k || 'S11', c[11], 40);
  PERFORM pg_temp.bal('11a', c[11], 90);
  PERFORM public.void_sale(k || 'S11', 'rc test', u);
  PERFORM pg_temp.bal('11b', c[11], 30);
  ok := ok || '11: bills 100 + 30, return 40 on the 100 -> 90; void the 100 -> 30'::text;

  -- 12. client holding an advance
  PERFORM pg_temp.pay(k || 'P12', c[12], 200);
  PERFORM pg_temp.sell(k || 'S12', c[12], 100, 'CREDIT', NULL, '2026-11-11');
  PERFORM pg_temp.bill(k || 'S12', 100, 'PAID');
  PERFORM pg_temp.bal('12a', c[12], -100, 200, 1);
  PERFORM pg_temp.ret(k || 'R12', k || 'S12', c[12], 40);
  PERFORM pg_temp.bal('12b', c[12], -140, 200, 1);
  ok := ok || '12: advance 200, bill 100 (PAID from it) -> -100; return 40 -> -140 (old: clamped to 0)'::text;

  -- 13. restore guard: a return put back by a restore re-derives nothing
  PERFORM pg_temp.sell(k || 'S13', c[13], 100, 'CREDIT', NULL, '2026-11-01');
  PERFORM set_config('app.restoring', 'on', true);
  INSERT INTO public.sales_returns (id, tenant_id, sale_id, client_id, client_name, items, total_amount, reason, date)
  VALUES (k || 'R13', t, k || 'S13', c[13], 'rc', '[]'::jsonb, 40, 'restore', DATE '2026-11-10');
  PERFORM set_config('app.restoring', '', true);
  PERFORM pg_temp.eq('13 stored untouched', (SELECT outstanding_balance FROM public.clients WHERE id = c[13]), 100);
  PERFORM pg_temp.eq('13 no journal', (SELECT count(*) FROM public.gl_journals WHERE reference_id = k || 'R13'), 0);
  ok := ok || '13: restoring on: return row written, balance stays 100, no journal'::text;

  -- 14. drift audit: every client above (returns included) is in agreement
  --     except 13 (written during a restore, so its stored figure is behind);
  --     real drift is still reported
  SELECT count(*) INTO n FROM public.audit_outstanding_drift(0.01) a WHERE a.tenant_id = t;
  PERFORM pg_temp.eq('14 drift rows (only the restored client)', n, 1);
  UPDATE public.clients SET outstanding_balance = 999 WHERE id = c[8];
  SELECT count(*) INTO n FROM public.audit_outstanding_drift(0.01) a WHERE a.tenant_id = t;
  PERFORM pg_temp.eq('14 real drift reported', n, 2);

  -- no return wrote a cash-book row
  PERFORM pg_temp.eq('no return cash rows', (SELECT count(*) FROM public.account_transactions a
     WHERE a.tenant_id = t AND a.ref_id IN (SELECT id FROM public.sales_returns WHERE tenant_id = t)), 0);
  ok := ok || '14: audit flags only the restored client and a planted drift; no return wrote a cash-book row'::text;

  RAISE EXCEPTION 'ALL OK (% checks): %', cardinality(ok), array_to_string(ok, ' || ');
END
$t$;
