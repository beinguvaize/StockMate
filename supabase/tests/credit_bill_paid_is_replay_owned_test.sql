-- ==============================================================
-- A client's credit bill keeps the paid the replay gives it (20270236)
-- ==============================================================
-- One DO block ending in RAISE EXCEPTION: always rolls back. DEV only.
-- Works whether edit_sale returns void or jsonb, with or without 20270233 /
-- 20270234 / 20270235. Every edit is sent twice: the second must change
-- nothing in the shop. Figures are made up.
--   a  F3: K1 credit 500 (older, unpaid), K2 credit 1000 with 300 at the
--      counter (CP-K2's money on K1 by age). Edit K2 paid 300, edit K1 paid
--      300, edit K1 paid 0 (what the web sends), edit K2 paid 0: nothing
--      moves, the client owes 1200 throughout.
--   b  K2's total lowered (the replay runs): the money stays on K1, owed 1100
--   c  a credit bill with a new receipt on it: paid typed 0 or 1000 changes
--      nothing (paid 400 = the receipt)
--   d  an unpaid cash bill made credit with an older receipt in the pool:
--      the replay puts the receipt on it (paid 200), typed paid ignored
--   e  a credit bill of no client (walk-in): the typed paid is written, as before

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
    p_payment_status => 'PARTIAL', p_paid_amount => p_paid, p_date => '2026-12-10', p_shop_id => p_shop,
    p_user_id => p_user, p_tenant_id => p_tenant);
  f1 := pg_temp.fp(p_tenant);
  PERFORM public.edit_sale(p_id => p_id, p_items => '[]'::jsonb, p_total_amount => p_total, p_payment_method => p_method,
    p_payment_status => 'PARTIAL', p_paid_amount => p_paid, p_date => '2026-12-10', p_shop_id => p_shop,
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
  t uuid := gen_random_uuid(); u uuid := gen_random_uuid(); k text; ok text[] := '{}'; s text;
BEGIN
  k := 'CP' || tag || '-';
  INSERT INTO public.tenants (id, name, slug) VALUES (t, 'credit paid test ' || tag, 'cp-test-' || tag);
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (u::text, 'test owner', t, ARRAY['OWNER']);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', u, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', u::text, true);
  INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance, is_default) VALUES
    (k || 'CASH', t, 'Cash', 'CASH', 0, true), (k || 'UPI', t, 'UPI', 'UPI', 0, true);
  INSERT INTO public.clients (id, tenant_id, name) VALUES
    (k || 'C1', t, 'client one'), (k || 'C2', t, 'client two'), (k || 'C3', t, 'client three');

  -- a: F3
  PERFORM public.process_sale(p_id => k || 'K1', p_shop_id => k || 'C1', p_items => '[]'::jsonb, p_total_amount => 500,
    p_payment_method => 'CREDIT', p_payment_status => 'UNPAID', p_date => '2026-12-09', p_user_id => u, p_tenant_id => t, p_paid_amount => 0);
  PERFORM public.process_sale(p_id => k || 'K2', p_shop_id => k || 'C1', p_items => '[]'::jsonb, p_total_amount => 1000,
    p_payment_method => 'CREDIT', p_payment_status => 'PARTIAL', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 300);
  s := pg_temp.st(k || 'K1') || ' / ' || pg_temp.st(k || 'K2');
  PERFORM pg_temp.eqt('a0', s || ' owed ' || pg_temp.owed(k || 'C1'),
    '500.00 300.00 0.00 CREDIT PARTIAL | - / 1000.00 0.00 0.00 CREDIT UNPAID | - owed 1200.00');
  PERFORM pg_temp.eqt('a1 K2 paid 300', pg_temp.ed(k || 'K2', 1000, 300, 'CREDIT', k || 'C1', u, t)
      || ' | ' || pg_temp.st(k || 'K1') || ' / ' || pg_temp.st(k || 'K2') || ' owed ' || pg_temp.owed(k || 'C1'),
    'ok | ' || s || ' owed 1200.00');
  PERFORM pg_temp.eqt('a2 K1 paid 300', pg_temp.ed(k || 'K1', 500, 300, 'CREDIT', k || 'C1', u, t)
      || ' | ' || pg_temp.st(k || 'K1') || ' / ' || pg_temp.st(k || 'K2') || ' owed ' || pg_temp.owed(k || 'C1'),
    'ok | ' || s || ' owed 1200.00');
  PERFORM pg_temp.eqt('a3 K1 paid 0 (web)', pg_temp.ed(k || 'K1', 500, 0, 'CREDIT', k || 'C1', u, t)
      || ' | ' || pg_temp.st(k || 'K1') || ' / ' || pg_temp.st(k || 'K2') || ' owed ' || pg_temp.owed(k || 'C1'),
    'ok | ' || s || ' owed 1200.00');
  PERFORM pg_temp.eqt('a4 K2 paid 0 (web)', pg_temp.ed(k || 'K2', 1000, 0, 'CREDIT', k || 'C1', u, t)
      || ' | ' || pg_temp.st(k || 'K1') || ' / ' || pg_temp.st(k || 'K2') || ' owed ' || pg_temp.owed(k || 'C1'),
    'ok | ' || s || ' owed 1200.00');
  PERFORM pg_temp.eqt('a5 cash rows', (SELECT string_agg(format('%s %s %s', ref_id, direction, amount::numeric(12,2)), ', ')
      FROM public.account_transactions WHERE tenant_id = t), 'CP-' || k || 'K2 IN 300.00');
  ok := ok || 'a: F3 K1 500 unpaid + K2 1000 with 300 at the counter (on K1 by age): K2 paid 300, K1 paid 300, K1 paid 0, K2 paid 0 (each twice): nothing moves, owed 1200, one cash row (CP-K2)'::text;

  -- b: K2 total lowered: the replay runs, the counter money stays on K1
  PERFORM pg_temp.eqt('b K2 total 900', pg_temp.ed(k || 'K2', 900, 300, 'CREDIT', k || 'C1', u, t)
      || ' | ' || pg_temp.st(k || 'K1') || ' / ' || pg_temp.st(k || 'K2') || ' owed ' || pg_temp.owed(k || 'C1'),
    'ok | 500.00 300.00 0.00 CREDIT PARTIAL | - / 900.00 0.00 0.00 CREDIT UNPAID | - owed 1100.00');
  ok := ok || 'b: K2 1000 -> 900 typed 300: the 300 stays on K1, K2 0, owed 1100'::text;

  -- c: a credit bill with a new receipt on it
  PERFORM public.process_sale(p_id => k || 'R', p_shop_id => k || 'C2', p_items => '[]'::jsonb, p_total_amount => 1000,
    p_payment_method => 'CREDIT', p_payment_status => 'UNPAID', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 0);
  PERFORM public.settle_client_payment(p_id => k || 'PR', p_tenant_id => t, p_client_id => k || 'C2', p_amount => 400,
    p_date => '2026-12-11', p_method => 'CASH', p_notes => NULL, p_recorded_by => u::text, p_bills => ARRAY[k || 'R']);
  PERFORM pg_temp.eqt('c paid 0', pg_temp.ed(k || 'R', 1000, 0, 'CREDIT', k || 'C2', u, t) || ' | ' || pg_temp.st(k || 'R') || ' owed ' || pg_temp.owed(k || 'C2'),
    'ok | 1000.00 400.00 400.00 CREDIT PARTIAL | - owed 600.00');
  PERFORM pg_temp.eqt('c paid 1000', pg_temp.ed(k || 'R', 1000, 1000, 'CREDIT', k || 'C2', u, t) || ' | ' || pg_temp.st(k || 'R') || ' owed ' || pg_temp.owed(k || 'C2'),
    'ok | 1000.00 400.00 400.00 CREDIT PARTIAL | - owed 600.00');
  ok := ok || 'c: credit bill with a 400 receipt: typed 0 and typed 1000 change nothing (paid 400, owed 600)'::text;

  -- d: an unpaid cash bill made credit, an older receipt in the pool
  PERFORM public.process_sale(p_id => k || 'D', p_shop_id => k || 'C3', p_items => '[]'::jsonb, p_total_amount => 600,
    p_payment_method => 'CASH', p_payment_status => 'UNPAID', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 0);
  PERFORM set_config('app.restoring', 'on', true);
  INSERT INTO public.client_payments (id, tenant_id, client_id, amount, date, payment_method, notes, recorded_by)
  VALUES (k || 'OLD', t, k || 'C3', 200, '2026-12-11', 'CASH', 'old receipt', u::text);
  PERFORM set_config('app.restoring', '', true);
  PERFORM pg_temp.eqt('d cash to credit', pg_temp.ed(k || 'D', 600, 500, 'CREDIT', k || 'C3', u, t) || ' | ' || pg_temp.st(k || 'D') || ' owed ' || pg_temp.owed(k || 'C3'),
    'ok | 600.00 200.00 0.00 CREDIT PARTIAL | - owed 400.00');
  ok := ok || 'd: unpaid cash bill 600 -> credit typed 500 with a 200 old receipt in the pool: paid 200 (the receipt), owed 400'::text;

  -- e: a credit bill of no client
  PERFORM public.process_sale(p_id => k || 'W', p_shop_id => NULL, p_items => '[]'::jsonb, p_total_amount => 300,
    p_payment_method => 'CREDIT', p_payment_status => 'UNPAID', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 0);
  PERFORM pg_temp.eqt('e walk-in credit', pg_temp.ed(k || 'W', 300, 100, 'CREDIT', NULL, u, t) || ' | ' || pg_temp.st(k || 'W'),
    'ok | 300.00 100.00 0.00 CREDIT PARTIAL | -');
  ok := ok || 'e: credit bill of no client typed 100: written as before (no payments to spread)'::text;

  PERFORM pg_temp.eqt('audit clean', (SELECT count(*)::text FROM public.audit_sale_ledger(t)), '0');
  RAISE EXCEPTION 'ALL OK (rolled back): %', array_to_string(ok, E'\n  ');
END
$t$;
