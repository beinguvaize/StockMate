-- ==============================================================
-- Cash return and refund (20270186-20270189)
-- ==============================================================
-- One DO block ending in RAISE EXCEPTION ('ALL OK' with the figures, or
-- 'FAIL ...'), so nothing persists. Builds its own throwaway shops (fresh ids
-- every run: DELETE is a soft delete, so a reused id would silently no-op).
-- Run on DEV:  supabase db query --linked -f supabase/tests/client_refund_test.sql
--
--   1  paid cash bill, full return, refund in full by cash
--   2  part refund now, the rest later by UPI
--   3  unpaid credit bill: refund refused; return alone lowers what is owed
--   4  part-paid credit bill (1,200 of 2,000), return 1,000: 200 ok, 201 refused
--   5  the customer owes on another bill: the cap is lowered by it
--   6  walk-in return: cash-book row, no second cash GL line; part refused
--   7  refund_client_credit: above the credit refused, exactly the credit -> 0
--   8  same id twice (both RPCs): one refund
--   9  delete refund: cash book, GL, balance back; reverse / void refused
--      while a refund lives, allowed after the delete
--  10  the old 10-argument call shapes (web, phone, till) resolve; one signature
--  11  stored balance = _client_balance = audit_outstanding_drift quiet; GL
--      balanced; restore round trip keeps refunds; a backup without the table
--      restores a shop with no refunds and is refused for one with refunds
--  12  permissions: STAFF refused, Custom with sales.edit allowed to refund but
--      not to delete, another shop refused, anon has no EXECUTE / SELECT
-- Concurrency (two sessions at once) is not testable in one block: see the
-- PR for the two-session run.

CREATE OR REPLACE FUNCTION pg_temp.eq(p_label text, p_got numeric, p_want numeric) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  IF p_got IS DISTINCT FROM p_want THEN RAISE EXCEPTION 'FAIL %: got % want %', p_label, p_got, p_want; END IF;
END $$;

CREATE OR REPLACE FUNCTION pg_temp.eqt(p_label text, p_got text, p_want text) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  IF p_got IS DISTINCT FROM p_want THEN RAISE EXCEPTION 'FAIL %: got [%] want [%]', p_label, p_got, p_want; END IF;
END $$;

-- run a statement; 'OK' or '<HINT>|<message>'
CREATE OR REPLACE FUNCTION pg_temp.try(p_sql text) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE m text; h text;
BEGIN
  EXECUTE p_sql;
  RETURN 'OK';
EXCEPTION WHEN OTHERS THEN
  GET STACKED DIAGNOSTICS m = MESSAGE_TEXT, h = PG_EXCEPTION_HINT;
  RETURN COALESCE(h, '') || '|' || m;
END $$;

-- stored balance and the definition must agree; returns the balance
CREATE OR REPLACE FUNCTION pg_temp.bal(p_label text, p_client text, p_want numeric) RETURNS numeric
LANGUAGE plpgsql AS $$
DECLARE v_stored numeric; v_def numeric;
BEGIN
  SELECT outstanding_balance, public._client_balance(tenant_id, id) INTO v_stored, v_def
    FROM public.clients WHERE id = p_client;
  IF v_stored IS DISTINCT FROM p_want OR v_def IS DISTINCT FROM p_want THEN
    RAISE EXCEPTION 'FAIL % balance: stored % definition % want %', p_label, v_stored, v_def, p_want;
  END IF;
  RETURN v_def;
END $$;

-- the cash-book rows of one refund: "OUT 1180.00 CASH@CASH" ...
CREATE OR REPLACE FUNCTION pg_temp.cash(p_ref text) RETURNS text
LANGUAGE sql AS $$
  SELECT COALESCE(string_agg(a.direction || ' ' || to_char(a.amount, 'FM999999990.00') || ' ' || a.mode || '@' || ac.type, ', '
                             ORDER BY a.id), '-')
    FROM public.account_transactions a LEFT JOIN public.accounts ac ON ac.id = a.account_id
   WHERE a.ref_type = 'CLIENT_REFUND' AND a.ref_id = p_ref;
$$;

-- the GL lines of one source: "Dr1100 1180.00, Cr1000 1180.00"
CREATE OR REPLACE FUNCTION pg_temp.gl(p_type text, p_ref text) RETURNS text
LANGUAGE sql AS $$
  SELECT COALESCE(string_agg(CASE WHEN l.debit > 0 THEN 'Dr' || ga.code || ' ' || to_char(l.debit, 'FM999999990.00')
                                  ELSE 'Cr' || ga.code || ' ' || to_char(l.credit, 'FM999999990.00') END, ', '
                             ORDER BY (l.debit > 0) DESC, ga.code), '-')
    FROM public.gl_journals g JOIN public.gl_lines l ON l.journal_id = g.id JOIN public.gl_accounts ga ON ga.id = l.account_id
   WHERE g.reference_type = p_type AND g.reference_id = p_ref;
$$;

CREATE OR REPLACE FUNCTION pg_temp.sell(p_id text, p_client text, p_total numeric, p_method text, p_paid numeric) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  PERFORM public.process_sale(
    p_id             => p_id,
    p_shop_id        => p_client,
    p_items          => '[]'::jsonb,
    p_total_amount   => p_total,
    p_payment_method => p_method,
    p_payment_status => CASE WHEN p_method = 'CREDIT' AND COALESCE(p_paid, 0) = 0 THEN 'UNPAID'
                             WHEN p_method = 'CREDIT' THEN 'PARTIAL'
                             ELSE 'PAID' END,
    p_date           => '2026-12-01',
    p_user_id        => current_setting('rf_test.user')::uuid,
    p_tenant_id      => current_setting('rf_test.tenant')::uuid,
    p_paid_amount    => p_paid);
END $$;

-- the web / phone call: the 10 named parameters, plus the two new ones when given
CREATE OR REPLACE FUNCTION pg_temp.ret_sql(p_id text, p_sale text, p_client text, p_amount numeric,
                                            p_refund numeric DEFAULT NULL, p_method text DEFAULT NULL) RETURNS text
LANGUAGE sql AS $$
  SELECT format('SELECT public.process_sales_return(p_id => %L, p_tenant_id => %L::uuid, p_sale_id => %L, p_invoice_id => NULL,
                   p_client_id => %L, p_client_name => %L, p_items => ''[]''::jsonb, p_total_amount => %s, p_reason => ''rf test'',
                   p_date => DATE ''2026-12-05''%s)',
                p_id, current_setting('rf_test.tenant'), p_sale, p_client, CASE WHEN p_client IS NULL THEN NULL ELSE 'rf client' END,
                p_amount,
                CASE WHEN p_refund IS NULL AND p_method IS NULL THEN ''
                     ELSE format(', p_refund_amount => %s, p_refund_method => %L', COALESCE(p_refund::text, 'NULL'), p_method) END);
$$;

CREATE OR REPLACE FUNCTION pg_temp.credit_sql(p_id text, p_client text, p_amount numeric, p_method text) RETURNS text
LANGUAGE sql AS $$
  SELECT format('SELECT public.refund_client_credit(%L, %L::uuid, %L, %s, %L, DATE ''2026-12-08'')',
                p_id, current_setting('rf_test.tenant'), p_client, p_amount, p_method);
$$;

CREATE OR REPLACE FUNCTION pg_temp.as_user(p_user uuid) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('sub', p_user, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', p_user::text, true);
END $$;

DO $t$
DECLARE
  tag text := substr(md5(gen_random_uuid()::text), 1, 6);
  t   uuid := gen_random_uuid();  u   uuid := gen_random_uuid();
  t2  uuid := gen_random_uuid();  u2  uuid := gen_random_uuid();
  us  uuid := gen_random_uuid();  uc  uuid := gen_random_uuid();
  k   text;  c text[] := ARRAY[]::text[];  i int;  n int;
  r   jsonb; s text; v numeric; v2 numeric;
  job uuid;  rr record;  page jsonb;  off int;  chunk int;
  ok  text[] := ARRAY[]::text[];
BEGIN
  k := 'RFT' || tag || '-';
  PERFORM set_config('rf_test.tenant', t::text, true);
  PERFORM set_config('rf_test.user', u::text, true);
  INSERT INTO public.tenants (id, name, slug) VALUES (t, 'Refund test ' || tag, 'rf-test-' || tag);
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (u::text, 'rf owner', t, ARRAY['OWNER']);
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (us::text, 'rf staff', t, ARRAY['STAFF']);
  INSERT INTO public.users (id, name, tenant_id, roles, permissions)
  VALUES (uc::text, 'rf custom', t, ARRAY['CUSTOM'], '{"sales":{"view":true,"edit":true}}'::jsonb);
  PERFORM pg_temp.as_user(u);
  INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance, is_default)
  VALUES (k || 'CASH', t, 'Cash', 'CASH', 0, true), (k || 'UPI', t, 'UPI', 'UPI', 0, false), (k || 'BANK', t, 'Bank', 'BANK', 0, false);
  FOR i IN 1..12 LOOP
    c := c || (k || 'C' || i);
    INSERT INTO public.clients (id, tenant_id, name, credit_limit) VALUES (k || 'C' || i, t, 'rf client ' || i, 0);
  END LOOP;

  -- a second shop with no refunds, for the old-backup restore
  INSERT INTO public.tenants (id, name, slug) VALUES (t2, 'Refund test B ' || tag, 'rf-test-b-' || tag);
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (u2::text, 'rf owner b', t2, ARRAY['OWNER']);
  INSERT INTO public.clients (id, tenant_id, name) VALUES (k || 'B1', t2, 'rf b client');

  -- ── 1. paid cash bill 1,180, full return, refund 1,180 cash ──────────────
  PERFORM pg_temp.sell(k || 'S1', c[1], 1180, 'CASH', 1180);
  v := pg_temp.bal('1 before', c[1], 0);
  s := pg_temp.try(pg_temp.ret_sql(k || 'R1', k || 'S1', c[1], 1180, 1180, 'CASH'));
  PERFORM pg_temp.eqt('1 return+refund', s, 'OK');
  v2 := pg_temp.bal('1 after', c[1], 0);
  PERFORM pg_temp.eqt('1 cash book', pg_temp.cash('RFD-' || k || 'R1'), 'OUT 1180.00 CASH@CASH');
  PERFORM pg_temp.eqt('1 refund GL', pg_temp.gl('CLIENT_REFUND', 'RFD-' || k || 'R1'), 'Dr1100 1180.00, Cr1000 1180.00');
  PERFORM pg_temp.eqt('1 return GL', pg_temp.gl('SALE_RETURN', k || 'R1'), 'Dr4000 1180.00, Cr1100 1180.00');
  ok := ok || format('1: balance %s -> %s; cash book %s; refund GL %s; return GL %s',
                     v, v2, pg_temp.cash('RFD-' || k || 'R1'), pg_temp.gl('CLIENT_REFUND', 'RFD-' || k || 'R1'), pg_temp.gl('SALE_RETURN', k || 'R1'));

  -- ── 2. return 590, refund 400 now, 190 later by UPI ──────────────────────
  PERFORM pg_temp.sell(k || 'S2', c[2], 1180, 'CASH', 1180);
  PERFORM pg_temp.eqt('2 return+refund', pg_temp.try(pg_temp.ret_sql(k || 'R2', k || 'S2', c[2], 590, 400, 'CASH')), 'OK');
  v := pg_temp.bal('2 after part', c[2], -190);
  PERFORM pg_temp.eqt('2 cash', pg_temp.cash('RFD-' || k || 'R2'), 'OUT 400.00 CASH@CASH');
  PERFORM pg_temp.eqt('2 later', pg_temp.try(pg_temp.credit_sql(k || 'P2', c[2], 190, 'UPI')), 'OK');
  v2 := pg_temp.bal('2 after rest', c[2], 0);
  PERFORM pg_temp.eqt('2 later cash', pg_temp.cash(k || 'P2'), 'OUT 190.00 UPI@UPI');
  PERFORM pg_temp.eqt('2 later GL', pg_temp.gl('CLIENT_REFUND', k || 'P2'), 'Dr1100 190.00, Cr1000 190.00');
  ok := ok || format('2: return 590, refund 400 -> balance %s (190 left as credit); pay back 190 UPI -> %s, cash %s',
                     v, v2, pg_temp.cash(k || 'P2'));

  -- ── 3. unpaid credit bill 2,000: refund refused, return alone lowers it ──
  PERFORM pg_temp.sell(k || 'S3', c[3], 2000, 'CREDIT', NULL);
  v := pg_temp.bal('3 before', c[3], 2000);
  s := pg_temp.try(pg_temp.ret_sql(k || 'R3', k || 'S3', c[3], 500, 100, 'CASH'));
  PERFORM pg_temp.eqt('3 refused', split_part(s, '|', 1), 'REFUND_OVER_CREDIT');
  PERFORM pg_temp.eq('3 nothing written', (SELECT count(*) FROM public.sales_returns WHERE id = k || 'R3'), 0);
  PERFORM pg_temp.eq('3 no refund', (SELECT count(*) FROM public.client_refunds WHERE return_id = k || 'R3'), 0);
  PERFORM pg_temp.bal('3 unchanged', c[3], 2000);
  PERFORM pg_temp.eqt('3 return alone', pg_temp.try(pg_temp.ret_sql(k || 'R3', k || 'S3', c[3], 500)), 'OK');
  v2 := pg_temp.bal('3 after', c[3], 1500);
  ok := ok || format('3: owes %s; return 500 + refund 100 refused [%s]; return alone -> owes %s', v, s, v2);

  -- ── 4. credit bill 2,000 part-paid 1,200, return 1,000: 200 may go back ──
  PERFORM pg_temp.sell(k || 'S4', c[4], 2000, 'CREDIT', 1200);
  v := pg_temp.bal('4 before', c[4], 800);
  s := pg_temp.try(pg_temp.ret_sql(k || 'R4', k || 'S4', c[4], 1000, 201, 'CASH'));
  PERFORM pg_temp.eqt('4 201 refused', s, 'REFUND_OVER_CREDIT|Only Rs 200.00 can be paid back: that is the credit this customer holds.');
  PERFORM pg_temp.eqt('4 200 ok', pg_temp.try(pg_temp.ret_sql(k || 'R4', k || 'S4', c[4], 1000, 200, 'CASH')), 'OK');
  v2 := pg_temp.bal('4 after', c[4], 0);
  ok := ok || format('4: owes %s; return 1000 + refund 201 refused [%s]; refund 200 -> %s, cash %s',
                     v, s, v2, pg_temp.cash('RFD-' || k || 'R4'));

  -- ── 5. owes 300 on another bill: cap 1,180 - 300 = 880 ───────────────────
  PERFORM pg_temp.sell(k || 'S5a', c[5], 1180, 'CASH', 1180);
  PERFORM pg_temp.sell(k || 'S5b', c[5], 300, 'CREDIT', NULL);
  v := pg_temp.bal('5 before', c[5], 300);
  s := pg_temp.try(pg_temp.ret_sql(k || 'R5', k || 'S5a', c[5], 1180, 881, 'BANK'));
  PERFORM pg_temp.eqt('5 881 refused', split_part(s, '|', 1), 'REFUND_OVER_CREDIT');
  PERFORM pg_temp.eqt('5 880 ok', pg_temp.try(pg_temp.ret_sql(k || 'R5', k || 'S5a', c[5], 1180, 880, 'BANK')), 'OK');
  v2 := pg_temp.bal('5 after', c[5], 0);
  PERFORM pg_temp.eqt('5 cash', pg_temp.cash('RFD-' || k || 'R5'), 'OUT 880.00 BANK@BANK');
  ok := ok || format('5: owes %s on S5b; return 1180 of S5a: 881 refused [%s]; 880 BANK -> %s', v, s, v2);

  -- ── 6. walk-in ───────────────────────────────────────────────────────────
  PERFORM pg_temp.sell(k || 'W1', NULL, 590, 'CASH', 590);
  s := pg_temp.try(pg_temp.ret_sql(k || 'RW0', k || 'W1', NULL, 590, 300, NULL));
  PERFORM pg_temp.eqt('6 part refused', s, 'WALKIN_REFUND_IS_FULL|A walk-in return is paid back in full: Rs 590.00.');
  PERFORM pg_temp.eqt('6 return', pg_temp.try(pg_temp.ret_sql(k || 'RW1', k || 'W1', NULL, 590)), 'OK');
  PERFORM pg_temp.eqt('6 refund row', (SELECT format('%s %s %s %s', amount, method, source, COALESCE(client_id, 'walk-in'))
                                         FROM public.client_refunds WHERE id = 'RFD-' || k || 'RW1'), '590.00 CASH RETURN walk-in');
  PERFORM pg_temp.eqt('6 cash book', pg_temp.cash('RFD-' || k || 'RW1'), 'OUT 590.00 CASH@CASH');
  PERFORM pg_temp.eqt('6 no refund journal', pg_temp.gl('CLIENT_REFUND', 'RFD-' || k || 'RW1'), '-');
  PERFORM pg_temp.eqt('6 return journal', pg_temp.gl('SALE_RETURN', k || 'RW1'), 'Dr4000 590.00, Cr1000 590.00');
  -- a walk-in return with UPI chosen
  PERFORM pg_temp.sell(k || 'W2', NULL, 100, 'CASH', 100);
  PERFORM pg_temp.eqt('6 upi', pg_temp.try(pg_temp.ret_sql(k || 'RW2', k || 'W2', NULL, 100, NULL, 'UPI')), 'OK');
  PERFORM pg_temp.eqt('6 upi cash', pg_temp.cash('RFD-' || k || 'RW2'), 'OUT 100.00 UPI@UPI');
  -- a walk-in "refund" to CREDIT is refused
  PERFORM pg_temp.sell(k || 'W3', NULL, 100, 'CASH', 100);
  s := pg_temp.try(pg_temp.ret_sql(k || 'RW3', k || 'W3', NULL, 100, NULL, 'CREDIT'));
  PERFORM pg_temp.eqt('6 credit refused', split_part(s, '|', 1), 'REFUND_METHOD');
  ok := ok || format('6: walk-in 590 part refund refused; return -> cash book %s, refund journal %s, return journal %s (one Cr1000); UPI walk-in -> %s',
                     pg_temp.cash('RFD-' || k || 'RW1'), pg_temp.gl('CLIENT_REFUND', 'RFD-' || k || 'RW1'),
                     pg_temp.gl('SALE_RETURN', k || 'RW1'), pg_temp.cash('RFD-' || k || 'RW2'));

  -- ── 7. pay back credit (an advance of 500) ───────────────────────────────
  PERFORM public.settle_client_payment(k || 'ADV7', t, c[7], 500, DATE '2026-12-02', 'CASH', NULL, NULL);
  v := pg_temp.bal('7 before', c[7], -500);
  s := pg_temp.try(pg_temp.credit_sql(k || 'P7', c[7], 501, 'CASH'));
  PERFORM pg_temp.eqt('7 501 refused', s, 'REFUND_OVER_CREDIT|Only Rs 500.00 can be paid back: that is the credit this customer holds.');
  r := public.refund_client_credit(k || 'P7', t, c[7], 500, 'cash', DATE '2026-12-08');
  PERFORM pg_temp.eqt('7 answer', format('%s %s %s %s', r->>'duplicate', r->>'amount', r->>'method', r->>'credit_left'), 'false 500.00 CASH 0');
  v2 := pg_temp.bal('7 after', c[7], 0);
  s := pg_temp.try(pg_temp.credit_sql(k || 'P7b', c[3], 1, 'CASH'));   -- owes 1500
  PERFORM pg_temp.eqt('7 owes refused', s, 'REFUND_OVER_CREDIT|This customer holds no credit to pay back. A return on an unpaid bill only lowers what they owe.');
  PERFORM pg_temp.eqt('7 no customer', split_part(pg_temp.try(pg_temp.credit_sql(k || 'P7c', NULL, 1, 'CASH')), '|', 1), 'WALKIN_NEEDS_RETURN');
  PERFORM pg_temp.eqt('7 zero', split_part(pg_temp.try(pg_temp.credit_sql(k || 'P7d', c[7], 0, 'CASH')), '|', 1), 'REFUND_AMOUNT');
  ok := ok || format('7: credit %s; 501 refused; 500 -> balance %s, answer %s', -v, v2, r::text);

  -- ── 8. same id twice ─────────────────────────────────────────────────────
  PERFORM public.settle_client_payment(k || 'ADV8', t, c[8], 300, DATE '2026-12-02', 'CASH', NULL, NULL);
  r := public.refund_client_credit(k || 'P8', t, c[8], 100, 'CASH', DATE '2026-12-08');
  r := public.refund_client_credit(k || 'P8', t, c[8], 100, 'CASH', DATE '2026-12-08');
  PERFORM pg_temp.eqt('8 duplicate', r->>'duplicate', 'true');
  PERFORM pg_temp.eq('8 one refund', (SELECT count(*) FROM public.client_refunds WHERE id = k || 'P8'), 1);
  PERFORM pg_temp.eq('8 one cash row', (SELECT count(*) FROM public.account_transactions WHERE ref_type = 'CLIENT_REFUND' AND ref_id = k || 'P8'), 1);
  PERFORM pg_temp.eq('8 one journal', (SELECT count(*) FROM public.gl_journals WHERE reference_type = 'CLIENT_REFUND' AND reference_id = k || 'P8'), 1);
  PERFORM pg_temp.bal('8 after', c[8], -200);
  PERFORM pg_temp.sell(k || 'S8', c[8], 400, 'CASH', 400);
  PERFORM pg_temp.eqt('8 return 1', pg_temp.try(pg_temp.ret_sql(k || 'R8', k || 'S8', c[8], 400, 150, 'CASH')), 'OK');
  PERFORM pg_temp.eqt('8 return 2', pg_temp.try(pg_temp.ret_sql(k || 'R8', k || 'S8', c[8], 400, 150, 'CASH')), 'OK');
  PERFORM pg_temp.eq('8 one return', (SELECT count(*) FROM public.sales_returns WHERE id = k || 'R8'), 1);
  PERFORM pg_temp.eq('8 one return refund', (SELECT count(*) FROM public.client_refunds WHERE return_id = k || 'R8'), 1);
  PERFORM pg_temp.eq('8 one return cash row', (SELECT count(*) FROM public.account_transactions WHERE ref_type = 'CLIENT_REFUND' AND ref_id = 'RFD-' || k || 'R8'), 1);
  v := pg_temp.bal('8 final', c[8], -450);
  ok := ok || format('8: refund_client_credit P8 twice -> 1 refund, 1 cash row, 1 journal, 2nd answer %s; return R8 + refund 150 twice -> 1 return, 1 refund; balance %s',
                     r::text, v);

  -- ── 9. delete a refund; reverse / void refused while it lives ────────────
  s := pg_temp.try(format('SELECT public.reverse_sales_return(%L, %L::uuid)', k || 'R1', t));
  PERFORM pg_temp.eqt('9 reverse refused', s, 'RETURN_HAS_REFUND|Money was paid back on this return. Delete that refund first, then undo the return.');
  s := pg_temp.try(format('SELECT public.void_sale(%L, ''rf test'', %L::uuid)', k || 'S1', u));
  PERFORM pg_temp.eqt('9 void refused', s, 'RETURN_HAS_REFUND|Money was paid back on a return of this bill. Delete that refund first, then void the bill.');
  -- 9b (20270190): edit_sale already refuses a bill with a return; a direct
  -- write on the bill (REST, any member) is refused while the refund lives
  s := pg_temp.try(format('SELECT public.edit_sale(p_id => %L, p_items => ''[]''::jsonb, p_total_amount => 500, p_payment_method => ''CASH'', p_payment_status => ''PAID'', p_paid_amount => 500, p_date => ''2026-12-01'', p_shop_id => %L, p_user_id => %L::uuid, p_tenant_id => %L::uuid)',
                          k || 'S1', c[1], u, t));
  PERFORM pg_temp.eqt('9b edit_sale refused', s, '|Cannot edit a sale that has returns. Reverse the return first.');
  FOR s IN SELECT unnest(ARRAY[
      format('UPDATE public.sales SET voided_at = now() WHERE id = %L', k || 'S1'),
      format('DELETE FROM public.sales WHERE id = %L', k || 'S1'),
      format('UPDATE public.sales SET deleted_at = now() WHERE id = %L', k || 'S1'),
      format('UPDATE public.sales SET "shopId" = %L WHERE id = %L', c[2], k || 'S1'),
      format('UPDATE public.sales SET "totalAmount" = 500 WHERE id = %L', k || 'S1')]) LOOP
    PERFORM pg_temp.eqt('9b direct write refused: ' || s, pg_temp.try(s),
      'RETURN_HAS_REFUND|Money was paid back on a return of this bill. Delete that refund first, then edit the bill.');
  END LOOP;
  PERFORM pg_temp.eqt('9b other columns still writable', pg_temp.try(format('UPDATE public.sales SET note = note WHERE id = %L', k || 'S1')), 'OK');
  PERFORM pg_temp.bal('9b balance unchanged', c[1], 0);
  ok := ok || '9b: edit_sale refused (bill has a return); direct void / delete / soft delete / client change / total change refused RETURN_HAS_REFUND; balance stays 0'::text;
  -- the state without the refund: as if only the return had been made
  v := pg_temp.bal('9 with refund', c[1], 0);
  r := public.delete_client_refund(t, 'RFD-' || k || 'R1');
  PERFORM pg_temp.eqt('9 delete answer', format('%s %s %s', r->>'deleted', r->>'already', r->>'credit_left'), 'true false 1180.00');
  v2 := pg_temp.bal('9 after delete', c[1], -1180);
  PERFORM pg_temp.eqt('9 cash gone', pg_temp.cash('RFD-' || k || 'R1'), '-');
  PERFORM pg_temp.eqt('9 GL gone', pg_temp.gl('CLIENT_REFUND', 'RFD-' || k || 'R1'), '-');
  PERFORM pg_temp.eqt('9 return GL kept', pg_temp.gl('SALE_RETURN', k || 'R1'), 'Dr4000 1180.00, Cr1100 1180.00');
  r := public.delete_client_refund(t, 'RFD-' || k || 'R1');
  PERFORM pg_temp.eqt('9 delete twice', r->>'already', 'true');
  PERFORM pg_temp.eqt('9 reverse ok', pg_temp.try(format('SELECT public.reverse_sales_return(%L, %L::uuid)', k || 'R1', t)), 'OK');
  PERFORM pg_temp.bal('9 after reverse', c[1], 0);
  PERFORM pg_temp.eqt('9 void ok', pg_temp.try(format('SELECT public.void_sale(%L, ''rf test'', %L::uuid)', k || 'S1', u)), 'OK');
  -- the twin with a return that stays: the same pre-refund state check on the
  -- part refund of case 2 (credit 190 comes back, cash book and GL lose 400)
  PERFORM public.delete_client_refund(t, 'RFD-' || k || 'R2');
  PERFORM pg_temp.bal('9 case 2 after delete', c[2], -400);
  ok := ok || format('9: reverse R1 and void S1 refused while refund lives; delete -> balance %s -> %s, cash %s, refund GL %s, return GL kept; then reverse and void OK',
                     v, v2, pg_temp.cash('RFD-' || k || 'R1'), pg_temp.gl('CLIENT_REFUND', 'RFD-' || k || 'R1'));

  -- ── 10. old call shapes ──────────────────────────────────────────────────
  PERFORM pg_temp.eq('10 one signature', (SELECT count(*) FROM pg_proc WHERE proname = 'process_sales_return' AND pronamespace = 'public'::regnamespace), 1);
  PERFORM pg_temp.sell(k || 'S10', c[10], 500, 'CASH', 500);
  -- web (useSales.js) and phone (returns_repository.dart): the 10 names
  PERFORM public.process_sales_return(p_id => k || 'R10a', p_tenant_id => t, p_sale_id => k || 'S10', p_invoice_id => NULL,
    p_client_id => c[10], p_client_name => 'rf client 10', p_items => '[]'::jsonb, p_total_amount => 100,
    p_reason => NULL, p_date => DATE '2026-12-05');
  -- till (till_process_return): 10 positional
  PERFORM public.process_sales_return(k || 'R10b', t, k || 'S10', NULL, c[10], 'rf client 10', '[]'::jsonb, 50::numeric, NULL::text, DATE '2026-12-05');
  PERFORM pg_temp.eq('10 no refund for a named return', (SELECT count(*) FROM public.client_refunds WHERE return_id IN (k || 'R10a', k || 'R10b')), 0);
  v := pg_temp.bal('10 credit', c[10], -150);
  -- the till's walk-in return through the same positional call
  PERFORM pg_temp.sell(k || 'W10', NULL, 80, 'CASH', 80);
  PERFORM public.process_sales_return(k || 'RW10', t, k || 'W10', NULL, NULL, NULL, '[]'::jsonb, 80::numeric, NULL::text, DATE '2026-12-05');
  PERFORM pg_temp.eqt('10 till walk-in', pg_temp.cash('RFD-' || k || 'RW10'), 'OUT 80.00 CASH@CASH');
  ok := ok || format('10: 1 signature (%s); named 10-arg + positional 10-arg resolve, named returns stay credit (balance %s), walk-in positional -> %s',
                     (SELECT oid::regprocedure::text FROM pg_proc WHERE proname = 'process_sales_return' AND pronamespace = 'public'::regnamespace),
                     v, pg_temp.cash('RFD-' || k || 'RW10'));

  -- ── 12. permissions ──────────────────────────────────────────────────────
  PERFORM public.settle_client_payment(k || 'ADV12', t, c[12], 300, DATE '2026-12-02', 'CASH', NULL, NULL);
  PERFORM pg_temp.as_user(us);   -- STAFF
  s := pg_temp.try(pg_temp.credit_sql(k || 'P12s', c[12], 10, 'CASH'));
  PERFORM pg_temp.eqt('12 staff credit', s, 'REFUND_NOT_ALLOWED|Only the owner, or a login allowed to edit Sales, can pay money back.');
  PERFORM pg_temp.sell(k || 'S12', c[12], 200, 'CASH', 200);
  s := pg_temp.try(pg_temp.ret_sql(k || 'R12s', k || 'S12', c[12], 100, 50, 'CASH'));
  PERFORM pg_temp.eqt('12 staff return refund', split_part(s, '|', 1), 'REFUND_NOT_ALLOWED');
  PERFORM pg_temp.eq('12 staff nothing written', (SELECT count(*) FROM public.sales_returns WHERE id = k || 'R12s'), 0);
  PERFORM pg_temp.sell(k || 'W12', NULL, 60, 'CASH', 60);
  PERFORM pg_temp.eqt('12 staff walk-in return', pg_temp.try(pg_temp.ret_sql(k || 'RW12', k || 'W12', NULL, 60)), 'OK');
  PERFORM pg_temp.eqt('12 staff delete', split_part(pg_temp.try(format('SELECT public.delete_client_refund(%L::uuid, %L)', t, 'RFD-' || k || 'RW12')), '|', 1), 'REFUND_DELETE_OWNER_ONLY');
  PERFORM pg_temp.as_user(uc);   -- Custom with sales.edit
  PERFORM pg_temp.eqt('12 custom credit', pg_temp.try(pg_temp.credit_sql(k || 'P12c', c[12], 10, 'CASH')), 'OK');
  PERFORM pg_temp.eqt('12 custom delete', split_part(pg_temp.try(format('SELECT public.delete_client_refund(%L::uuid, %L)', t, k || 'P12c')), '|', 1), 'REFUND_DELETE_OWNER_ONLY');
  PERFORM pg_temp.as_user(u2);   -- another shop's owner
  PERFORM pg_temp.eqt('12 other shop', pg_temp.try(pg_temp.credit_sql(k || 'P12o', c[12], 10, 'CASH')), '|Access denied');
  PERFORM pg_temp.eqt('12 other shop delete', pg_temp.try(format('SELECT public.delete_client_refund(%L::uuid, %L)', t, k || 'P12c')), '|Access denied');
  PERFORM pg_temp.as_user(u);
  SELECT string_agg(p.proname, ',' ORDER BY p.proname) INTO s
    FROM pg_proc p WHERE p.pronamespace = 'public'::regnamespace
     AND p.proname IN ('refund_client_credit', 'delete_client_refund', 'client_refund_limit', 'can_refund', '_client_refund_insert',
                       '_refund_money', '_restore_optional_tables', '_restore_table_has_rows', 'post_client_refund_to_ledger',
                       'gl_post_client_refunds', 'gl_post_client_refund_row', '_trg_client_refunds_recalc_outstanding',
                       'process_sales_return', 'reverse_sales_return', 'void_sale')
     AND has_function_privilege('anon', p.oid, 'EXECUTE');
  PERFORM pg_temp.eqt('12 anon execute', s, NULL);
  PERFORM pg_temp.eqt('12 anon select', has_table_privilege('anon', 'public.client_refunds', 'SELECT')::text, 'false');
  PERFORM pg_temp.eqt('12 client write', (has_table_privilege('authenticated', 'public.client_refunds', 'INSERT')
                                          OR has_table_privilege('authenticated', 'public.client_refunds', 'UPDATE')
                                          OR has_table_privilege('authenticated', 'public.client_refunds', 'DELETE'))::text, 'false');
  PERFORM pg_temp.eqt('12 internal', has_function_privilege('authenticated', 'public._client_refund_insert(text,uuid,text,text,numeric,text,date,text,text,text)', 'EXECUTE')::text, 'false');
  ok := ok || '12: STAFF refused (credit and return-with-refund, nothing written), STAFF walk-in return still OK; Custom sales.edit may refund, not delete; other shop Access denied; anon has no EXECUTE on any new/changed function nor SELECT on client_refunds; no client INSERT/UPDATE/DELETE'::text;

  -- ── limits helper ────────────────────────────────────────────────────────
  PERFORM pg_temp.eq('limit now', public.client_refund_limit(t, c[12], NULL), 290);
  PERFORM pg_temp.eq('limit on a return of 100', public.client_refund_limit(t, c[3], 100), 0);
  PERFORM pg_temp.eq('limit walk-in', public.client_refund_limit(t, NULL, 75), 75);

  -- ── 11a. balances, drift audit, GL ───────────────────────────────────────
  SELECT count(*) INTO n FROM public.clients cl
   WHERE cl.tenant_id = t AND cl.outstanding_balance IS DISTINCT FROM public._client_balance(t, cl.id);
  PERFORM pg_temp.eq('11 stored = definition', n, 0);
  SELECT count(*) INTO n FROM public.audit_outstanding_drift(0.01) a WHERE a.tenant_id = t;
  PERFORM pg_temp.eq('11 drift audit', n, 0);
  SELECT count(*) INTO n FROM (SELECT g.id FROM public.gl_journals g JOIN public.gl_lines l ON l.journal_id = g.id
                                 WHERE g.tenant_id = t GROUP BY g.id HAVING sum(l.debit) <> sum(l.credit)) x;
  PERFORM pg_temp.eq('11 every journal balanced', n, 0);
  SELECT sum(l.debit) - sum(l.credit) INTO v FROM public.gl_lines l WHERE l.tenant_id = t;
  PERFORM pg_temp.eq('11 books balanced', v, 0);
  -- cash book of refunds = live refunds
  SELECT COALESCE(sum(amount), 0) INTO v FROM public.client_refunds WHERE tenant_id = t AND deleted_at IS NULL;
  SELECT COALESCE(sum(amount), 0) INTO v2 FROM public.account_transactions WHERE tenant_id = t AND ref_type = 'CLIENT_REFUND';
  PERFORM pg_temp.eq('11 cash book = live refunds', v2, v);
  ok := ok || format('11a: %s clients stored = _client_balance; audit_outstanding_drift rows for the shop 0; every journal and the shop GL balanced; live refunds %s = cash-book OUT %s',
                     (SELECT count(*) FROM public.clients WHERE tenant_id = t), v, v2);

  -- ── 11b. restore (last: restore leaves app.restoring on for the transaction) ──
  -- back up shop t (it has refunds)
  job := public.restore_begin(t, '{"source":"client_refund_test"}');
  FOR rr IN SELECT * FROM public.shop_backup_tables() LOOP
    off := 0; chunk := 0;
    LOOP
      page := public.export_shop_table(t, rr.table_name, off, 1000);
      PERFORM public.restore_stage(job, rr.table_name, chunk, page);
      EXIT WHEN jsonb_array_length(page) < 1000;
      off := off + 1000; chunk := chunk + 1;
    END LOOP;
  END LOOP;
  SELECT md5(string_agg(to_jsonb(f)::text, '|' ORDER BY f.id)), count(*) INTO s, n FROM public.client_refunds f WHERE f.tenant_id = t;
  -- change after the backup: one more refund, one deleted
  PERFORM public.refund_client_credit(k || 'P11', t, c[12], 5, 'CASH', DATE '2026-12-09');
  PERFORM public.delete_client_refund(t, k || 'P12c');
  PERFORM pg_temp.eq('11 changed', (SELECT count(*) FROM public.client_refunds WHERE tenant_id = t), n + 1);
  r := public.restore_apply(job);
  PERFORM pg_temp.eqt('11 refunds restored exactly',
                      (SELECT md5(string_agg(to_jsonb(f)::text, '|' ORDER BY f.id)) FROM public.client_refunds f WHERE f.tenant_id = t), s);
  PERFORM pg_temp.eq('11 restored count', (r->'restored'->>'client_refunds')::numeric, n);

  -- an older backup (no client_refunds) of shop t, which has refunds: refused
  job := public.restore_begin(t, '{"source":"client_refund_test:old"}');
  FOR rr IN SELECT * FROM public.shop_backup_tables() WHERE table_name <> 'client_refunds' LOOP
    PERFORM public.restore_stage(job, rr.table_name, 0, public.export_shop_table(t, rr.table_name, 0, 5000));
  END LOOP;
  s := pg_temp.try(format('SELECT public.restore_apply(%L::uuid)', job));
  PERFORM pg_temp.eqt('11 old backup, shop with refunds', s,
    '|RESTORE_REFUSED: this backup does not contain client_refunds, so restoring it would erase them. Take a new backup with this version and restore that.');
  PERFORM pg_temp.eqt('11 status says so', (public.backup_status(t, ARRAY(SELECT table_name FROM public.shop_backup_tables() WHERE table_name <> 'client_refunds'), 2) -> 'file')::text,
                      '{"missing": ["client_refunds"], "restorable": false}');

  -- an older backup of shop t2, which has no refunds: restores
  PERFORM pg_temp.as_user(u2);
  PERFORM pg_temp.eqt('11 status b', (public.backup_status(t2, ARRAY(SELECT table_name FROM public.shop_backup_tables() WHERE table_name <> 'client_refunds'), 2) -> 'file')::text,
                      '{"missing": [], "restorable": true}');
  job := public.restore_begin(t2, '{"source":"client_refund_test:old-b"}');
  FOR rr IN SELECT * FROM public.shop_backup_tables() WHERE table_name <> 'client_refunds' LOOP
    PERFORM public.restore_stage(job, rr.table_name, 0, public.export_shop_table(t2, rr.table_name, 0, 5000));
  END LOOP;
  UPDATE public.clients SET name = 'changed' WHERE id = k || 'B1';
  PERFORM pg_temp.eqt('11 old backup, shop without refunds', pg_temp.try(format('SELECT public.restore_apply(%L::uuid)', job)), 'OK');
  PERFORM pg_temp.eqt('11 old backup restored', (SELECT name FROM public.clients WHERE id = k || 'B1'), 'rf b client');
  ok := ok || format('11b: backup with %s refunds, change (+1, -1), restore -> refunds byte-identical; old backup (no client_refunds) refused for a shop with refunds, restores a shop without; backup_status agrees', n);

  -- the restore guard on every new trigger
  SELECT string_agg(p.proname, ',') INTO s FROM pg_trigger tg JOIN pg_proc p ON p.oid = tg.tgfoid
   WHERE tg.tgrelid = 'public.client_refunds'::regclass AND NOT tg.tgisinternal
     AND (tg.tgtype & 4 = 4 OR tg.tgtype & 8 = 8) AND position('is_restoring()' in p.prosrc) = 0;
  PERFORM pg_temp.eqt('11 triggers guarded', s, NULL);

  RAISE EXCEPTION 'ALL OK (% checks groups):%', cardinality(ok), E'\n' || array_to_string(ok, E'\n');
END $t$;
