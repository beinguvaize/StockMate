-- ==============================================================
-- A voided bill takes its money out of the cash book (20270255)
-- ==============================================================
-- One DO block ending in RAISE EXCEPTION: always rolls back. Throwaway shop.
-- Passes with and without 20270225 / 20270228 / 20270229 / 20270230.
-- Before 20270255 it fails at a1 (the voided bill still has its cash row).
-- Local run, no Supabase: supabase/tests/void_takes_its_cash_rows_local.sh
--
--   a  cash bill 1,180 voided: no cash row, no GL journal of the bill or its
--      money; un-voided: the same row (same id), GL as before the void
--   b  60 at the till on the 10th, 120 by bank on the 12th: void and un-void
--      give back both rows, each on its own day, method and account
--   c  un-void below the 120 collected later: refused, nothing changed
--   d  UPI bill voided unpaid ("payment not received"): nothing kept;
--      un-voided with the total: 180 once
--   e  un-void with more money than before: the rows are back and only the
--      difference is new
--   f  void, un-void, void, un-void: still the same rows, never doubled
--   g  voided, then its date and method changed: no money posted
--   h  a bill voided before 20270255 (rows still there, none kept): un-void
--      does not double them
--   i  a client cannot write void_cash_rows (insert, live bill, voided bill)
--   j  while a shop is restored both triggers stand aside
--   k  a client's receipt on a bill is not touched: only SALE rows go
--   l  voided, then deleted: no rows; and a bill deleted without a void as before
--   n  (only with 20270230) a collection partly reversed: the collection and
--      its reversal come back as the pair they were
--   o  (until 20270240 refuses it) money taken on a voided bill is still booked,
--      and stands beside the bill's own rows after the un-void
--   m  the nightly check (audit_sale_ledger) is quiet for the shop

CREATE OR REPLACE FUNCTION pg_temp.eqt(p_label text, p_got text, p_want text) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  IF p_got IS DISTINCT FROM p_want THEN
    RAISE EXCEPTION 'FAIL %: got % want %', p_label, p_got, p_want;
  END IF;
END $$;

-- the bill's cash rows whole, but updated_at (it must move)
CREATE OR REPLACE FUNCTION pg_temp.whole(p_id text) RETURNS text
LANGUAGE sql AS $$
  SELECT COALESCE(string_agg((to_jsonb(a) - 'updated_at')::text, ' ; ' ORDER BY a.date, a.id), '-')
    FROM public.account_transactions a WHERE a.ref_type = 'SALE' AND a.ref_id = p_id
$$;

CREATE OR REPLACE FUNCTION pg_temp.brief(p_id text) RETURNS text
LANGUAGE sql AS $$
  SELECT COALESCE(string_agg(format('%s %s %s', a.date, a.mode, a.amount::numeric(12,2)), ' ; ' ORDER BY a.date, a.amount), '-')
    FROM public.account_transactions a WHERE a.ref_type = 'SALE' AND a.ref_id = p_id
$$;

-- the shop's GL: cash / receivables / sales (debit less credit)
CREATE OR REPLACE FUNCTION pg_temp.gl(p_tenant uuid) RETURNS text
LANGUAGE sql AS $$
  SELECT string_agg(format('%s %s', c.code, COALESCE((
           SELECT SUM(COALESCE(l.debit, 0) - COALESCE(l.credit, 0)) FROM public.gl_lines l
             JOIN public.gl_accounts g ON g.id = l.account_id
            WHERE l.tenant_id = p_tenant AND g.code = c.code), 0)::numeric(12,2)), ' / ' ORDER BY c.code)
    FROM (VALUES ('1000'), ('1100'), ('4000')) AS c(code)
$$;

CREATE OR REPLACE FUNCTION pg_temp.try_unvoid(p_id text, p_paid numeric, p_user uuid) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE v_state text; v_msg text; v_hint text;
BEGIN
  PERFORM public.unvoid_sale(p_id => p_id, p_paid_amount => p_paid, p_user_id => p_user);
  RETURN 'ok';
EXCEPTION WHEN OTHERS THEN
  GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE, v_msg = MESSAGE_TEXT, v_hint = PG_EXCEPTION_HINT;
  RETURN format('%s|%s|%s', v_state, v_hint, v_msg);
END $$;

DO $t$
DECLARE
  tag text := substr(md5(gen_random_uuid()::text), 1, 6);
  t uuid := gen_random_uuid(); u uuid := gen_random_uuid(); k text; ok text[] := '{}';
  v_rows text; v_gl text; v_id text; v_date text; v_kept jsonb;
BEGIN
  k := 'VC' || tag || '-';
  IF to_regclass('public.tenants') IS NOT NULL THEN
    EXECUTE 'INSERT INTO public.tenants (id, name, slug) VALUES ($1, $2, $3)' USING t, 'void cash test ' || tag, 'vc-test-' || tag;
  END IF;
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (u::text, 'test owner', t, ARRAY['OWNER']);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', u, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', u::text, true);
  PERFORM set_config('request.jwt.claim.role', 'authenticated', true);
  INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance, is_default) VALUES
    (k || 'CASH', t, 'Cash', 'CASH', 0, true), (k || 'UPI', t, 'UPI', 'UPI', 0, true), (k || 'BANK', t, 'Bank', 'BANK', 0, true);
  IF NOT EXISTS (SELECT 1 FROM public.gl_accounts WHERE tenant_id = t) THEN
    INSERT INTO public.gl_accounts (id, tenant_id, code, name, category, type, normal_balance)
    SELECT gen_random_uuid(), t, x.code, x.name, 'TEST', (jsonb_populate_record(NULL::public.gl_accounts, jsonb_build_object('type', x.ty))).type,
           (jsonb_populate_record(NULL::public.gl_accounts, jsonb_build_object('normal_balance', x.nb))).normal_balance
      FROM (VALUES ('1000','Cash','ASSET','DEBIT'), ('1100','Receivables','ASSET','DEBIT'), ('1200','Stock','ASSET','DEBIT'),
                   ('2000','Payables','LIABILITY','CREDIT'), ('2200','GST','LIABILITY','CREDIT'),
                   ('4000','Sales','REVENUE','CREDIT'), ('5000','Cost','EXPENSE','DEBIT')) AS x(code, name, ty, nb);
  END IF;
  INSERT INTO public.clients (id, tenant_id, name) VALUES (k || 'CL', t, 'Client');

  -- a
  PERFORM public.process_sale(p_id => k || 'A', p_shop_id => NULL, p_items => '[]'::jsonb, p_total_amount => 1180,
    p_payment_method => 'CASH', p_payment_status => 'PAID', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 1180);
  v_rows := pg_temp.whole(k || 'A'); v_gl := pg_temp.gl(t);
  PERFORM pg_temp.eqt('a0 before', pg_temp.brief(k || 'A') || ' | ' || v_gl, '2026-12-10 CASH 1180.00 | 1000 1180.00 / 1100 0.00 / 4000 -1180.00');
  PERFORM public.void_sale(p_id => k || 'A', p_reason => 'test', p_user_id => u);
  PERFORM pg_temp.eqt('a1 cash book after void', pg_temp.brief(k || 'A'), '-');
  PERFORM pg_temp.eqt('a2 GL after void', pg_temp.gl(t), '1000 0.00 / 1100 0.00 / 4000 0.00');
  PERFORM pg_temp.eqt('a3 unvoid', pg_temp.try_unvoid(k || 'A', NULL, u), 'ok');
  PERFORM pg_temp.eqt('a4 the same row', pg_temp.whole(k || 'A'), v_rows);
  PERFORM pg_temp.eqt('a5 the same GL', pg_temp.gl(t), v_gl);
  PERFORM pg_temp.eqt('a6 nothing kept on a live bill', (SELECT void_cash_rows::text FROM public.sales WHERE id = k || 'A'), NULL);
  ok := ok || 'a: void takes the cash row and both journals, un-void gives the same back'::text;

  -- b
  PERFORM public.process_sale(p_id => k || 'B', p_shop_id => NULL, p_items => '[]'::jsonb, p_total_amount => 180,
    p_payment_method => 'CASH', p_payment_status => 'PARTIAL', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 60);
  PERFORM public.settle_sale_payment(p_sale_id => k || 'B', p_amount => 120, p_tenant_id => t, p_method => 'BANK', p_date => '2026-12-12');
  v_rows := pg_temp.whole(k || 'B'); v_gl := pg_temp.gl(t);
  PERFORM pg_temp.eqt('b0 before', pg_temp.brief(k || 'B'), '2026-12-10 CASH 60.00 ; 2026-12-12 BANK 120.00');
  PERFORM public.void_sale(p_id => k || 'B', p_reason => 'test', p_user_id => u);
  PERFORM pg_temp.eqt('b1 after void', pg_temp.brief(k || 'B'), '-');
  PERFORM pg_temp.eqt('b2 GL is bill A only', pg_temp.gl(t), '1000 1180.00 / 1100 0.00 / 4000 -1180.00');
  PERFORM pg_temp.eqt('b3 kept', (SELECT jsonb_array_length(void_cash_rows)::text FROM public.sales WHERE id = k || 'B'), '2');

  -- c (on the voided bill B)
  PERFORM pg_temp.eqt('c1 refused', pg_temp.try_unvoid(k || 'B', 100, u),
    'P0001|PAID_BELOW_COLLECTED|PAID_BELOW_COLLECTED: This bill has ' || chr(8377) || '120.00 collected later; paid cannot go below that.');
  PERFORM pg_temp.eqt('c2 still voided, no rows, still kept', (SELECT (voided_at IS NOT NULL)::text || ' ' || pg_temp.brief(id)
    || ' ' || jsonb_array_length(void_cash_rows) FROM public.sales WHERE id = k || 'B'), 'true - 2');
  ok := ok || 'c: un-void below the money collected later refused, nothing changed'::text;

  PERFORM pg_temp.eqt('b4 unvoid', pg_temp.try_unvoid(k || 'B', 180, u), 'ok');
  PERFORM pg_temp.eqt('b5 the same rows', pg_temp.whole(k || 'B'), v_rows);
  PERFORM pg_temp.eqt('b6 the same GL', pg_temp.gl(t), v_gl);
  ok := ok || 'b: a later collection comes back on its own day, method and account'::text;

  -- d
  PERFORM public.process_sale(p_id => k || 'D', p_shop_id => NULL, p_items => '[]'::jsonb, p_total_amount => 180,
    p_payment_method => 'UPI', p_payment_status => 'PENDING', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 0);
  PERFORM public.void_sale(p_id => k || 'D', p_reason => 'UPI payment not received', p_user_id => u);
  PERFORM pg_temp.eqt('d1 nothing kept', (SELECT void_cash_rows::text FROM public.sales WHERE id = k || 'D'), NULL);
  PERFORM pg_temp.eqt('d2 unvoid', pg_temp.try_unvoid(k || 'D', 180, u), 'ok');
  PERFORM pg_temp.eqt('d3 once', pg_temp.brief(k || 'D'), '2026-12-10 UPI 180.00');
  ok := ok || 'd: UPI bill voided unpaid, un-voided paid: 180 once'::text;

  -- e
  PERFORM public.process_sale(p_id => k || 'E', p_shop_id => NULL, p_items => '[]'::jsonb, p_total_amount => 180,
    p_payment_method => 'CASH', p_payment_status => 'PARTIAL', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 60);
  PERFORM public.settle_sale_payment(p_sale_id => k || 'E', p_amount => 50, p_tenant_id => t, p_method => 'BANK', p_date => '2026-12-12');
  PERFORM public.void_sale(p_id => k || 'E', p_reason => 'test', p_user_id => u);
  PERFORM pg_temp.eqt('e1 unvoid', pg_temp.try_unvoid(k || 'E', 180, u), 'ok');
  PERFORM pg_temp.eqt('e2 sum', (SELECT SUM(amount)::numeric(12,2)::text FROM public.account_transactions WHERE ref_type = 'SALE' AND ref_id = k || 'E'), '180.00');
  PERFORM pg_temp.eqt('e3 the bank 50 is where it was', (SELECT count(*)::text FROM public.account_transactions
    WHERE ref_id = k || 'E' AND date = '2026-12-12' AND mode = 'BANK' AND amount = 50), '1');
  ok := ok || 'e: un-void with more money: only the difference is new'::text;

  -- f
  v_rows := pg_temp.whole(k || 'B'); v_gl := pg_temp.gl(t);
  FOR i IN 1..2 LOOP
    PERFORM public.void_sale(p_id => k || 'B', p_reason => 'test', p_user_id => u);
    PERFORM public.void_sale(p_id => k || 'B', p_reason => 'again', p_user_id => u);
    PERFORM pg_temp.eqt('f1 void ' || i, pg_temp.brief(k || 'B'), '-');
    PERFORM pg_temp.eqt('f2 unvoid ' || i, pg_temp.try_unvoid(k || 'B', 180, u), 'ok');
  END LOOP;
  PERFORM pg_temp.eqt('f3 rows', pg_temp.whole(k || 'B'), v_rows);
  PERFORM pg_temp.eqt('f4 GL', pg_temp.gl(t), v_gl);
  ok := ok || 'f: void and un-void twice, same rows, never doubled'::text;

  -- g
  PERFORM public.process_sale(p_id => k || 'G', p_shop_id => NULL, p_items => '[]'::jsonb, p_total_amount => 100,
    p_payment_method => 'CASH', p_payment_status => 'PAID', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 100);
  PERFORM public.void_sale(p_id => k || 'G', p_reason => 'test', p_user_id => u);
  UPDATE public.sales SET date = '2026-12-11' WHERE id = k || 'G';
  UPDATE public.sales SET "paymentMethod" = 'UPI' WHERE id = k || 'G';
  UPDATE public.sales SET "paidAmount" = 40 WHERE id = k || 'G';
  PERFORM pg_temp.eqt('g1 no money posted', pg_temp.brief(k || 'G'), '-');
  PERFORM pg_temp.eqt('g2 still kept', (SELECT jsonb_array_length(void_cash_rows)::text FROM public.sales WHERE id = k || 'G'), '1');
  ok := ok || 'g: editing a voided bill posts no money'::text;

  -- h: voided_at written with the triggers standing aside = voided before 20270255
  PERFORM public.process_sale(p_id => k || 'H', p_shop_id => NULL, p_items => '[]'::jsonb, p_total_amount => 100,
    p_payment_method => 'CASH', p_payment_status => 'PAID', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 100);
  v_rows := pg_temp.whole(k || 'H');
  PERFORM set_config('app.restoring', 'on', true);
  UPDATE public.sales SET voided_at = now(), status = 'VOIDED', "paymentStatus" = 'VOIDED' WHERE id = k || 'H';
  PERFORM set_config('app.restoring', '', true);
  PERFORM pg_temp.eqt('h1 rows there, none kept', pg_temp.whole(k || 'H') || COALESCE((SELECT void_cash_rows::text FROM public.sales WHERE id = k || 'H'), ''), v_rows);
  PERFORM pg_temp.eqt('h2 unvoid', pg_temp.try_unvoid(k || 'H', 100, u), 'ok');
  PERFORM pg_temp.eqt('h3 not doubled', pg_temp.whole(k || 'H'), v_rows);
  ok := ok || 'h: a bill voided before this is not doubled'::text;

  -- i
  UPDATE public.sales SET void_cash_rows = '[{"id":"FORGED"}]'::jsonb WHERE id = k || 'A';
  PERFORM pg_temp.eqt('i1 live bill', (SELECT void_cash_rows::text FROM public.sales WHERE id = k || 'A'), NULL);
  SELECT void_cash_rows INTO v_kept FROM public.sales WHERE id = k || 'G';
  UPDATE public.sales SET void_cash_rows = '[{"id":"FORGED"}]'::jsonb WHERE id = k || 'G';
  PERFORM pg_temp.eqt('i2 voided bill', (SELECT void_cash_rows::text FROM public.sales WHERE id = k || 'G'), v_kept::text);
  INSERT INTO public.sales (id, tenant_id, items, "totalAmount", "paidAmount", "paymentMethod", "paymentStatus", date, voided_at, void_cash_rows)
  VALUES (k || 'I', t, '[]', 10, 0, 'CASH', 'VOIDED', '2026-12-10', now(), '[{"id":"FORGED"}]');
  PERFORM pg_temp.eqt('i3 insert', (SELECT void_cash_rows::text FROM public.sales WHERE id = k || 'I'), NULL);
  ok := ok || 'i: void_cash_rows cannot be written by a client'::text;

  -- j
  PERFORM set_config('app.restoring', 'on', true);
  UPDATE public.sales SET voided_at = NULL, void_cash_rows = '[1]'::jsonb WHERE id = k || 'G';
  PERFORM set_config('app.restoring', '', true);
  PERFORM pg_temp.eqt('j1 restore writes what it is given', (SELECT void_cash_rows::text FROM public.sales WHERE id = k || 'G') || pg_temp.brief(k || 'G'), '[1]-');
  PERFORM set_config('app.restoring', 'on', true);
  UPDATE public.sales SET voided_at = now(), void_cash_rows = v_kept WHERE id = k || 'G';
  PERFORM set_config('app.restoring', '', true);
  ok := ok || 'j: both triggers stand aside in a restore'::text;

  -- k
  PERFORM public.process_sale(p_id => k || 'K', p_shop_id => k || 'CL', p_items => '[]'::jsonb, p_total_amount => 300,
    p_payment_method => 'CREDIT', p_payment_status => 'UNPAID', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 0);
  INSERT INTO public.client_payments (id, tenant_id, client_id, amount, date, payment_method)
  VALUES (k || 'CP', t, k || 'CL', 200, '2026-12-11', 'CASH');
  SELECT string_agg((to_jsonb(a) - 'updated_at')::text, ';' ORDER BY a.id) INTO v_rows
    FROM public.account_transactions a WHERE a.tenant_id = t AND a.ref_type IS DISTINCT FROM 'SALE';
  PERFORM pg_temp.eqt('k0 the receipt is in the cash book', (v_rows IS NOT NULL)::text, 'true');
  PERFORM public.void_sale(p_id => k || 'K', p_reason => 'test', p_user_id => u);
  PERFORM pg_temp.eqt('k1 the receipt stays', (SELECT string_agg((to_jsonb(a) - 'updated_at')::text, ';' ORDER BY a.id)
    FROM public.account_transactions a WHERE a.tenant_id = t AND a.ref_type IS DISTINCT FROM 'SALE'), v_rows);
  ok := ok || 'k: a client receipt is not touched by a void'::text;

  -- l
  UPDATE public.sales SET deleted_at = now() WHERE id = k || 'G';
  PERFORM pg_temp.eqt('l1 voided then deleted', pg_temp.brief(k || 'G'), '-');
  UPDATE public.sales SET deleted_at = now() WHERE id = k || 'H';
  PERFORM pg_temp.eqt('l2 deleted only', pg_temp.brief(k || 'H'), '-');
  ok := ok || 'l: a delete removes the rows as before'::text;

  -- n
  IF to_regprocedure('public.reverse_sale_collection(text,text,numeric,text,text)') IS NOT NULL THEN
    PERFORM public.process_sale(p_id => k || 'N', p_shop_id => NULL, p_items => '[]'::jsonb, p_total_amount => 180,
      p_payment_method => 'CASH', p_payment_status => 'PARTIAL', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 60);
    PERFORM public.settle_sale_payment(p_sale_id => k || 'N', p_amount => 120, p_tenant_id => t, p_method => 'BANK', p_date => '2026-12-12');
    EXECUTE 'SELECT public.reverse_sale_collection($1, NULL, 100, ''typed wrong'', $2)' USING k || 'N', k || 'op';
    v_rows := pg_temp.whole(k || 'N');
    PERFORM pg_temp.eqt('n0 three rows', (SELECT count(*)::text FROM public.account_transactions WHERE ref_id = k || 'N'), '3');
    PERFORM public.void_sale(p_id => k || 'N', p_reason => 'test', p_user_id => u);
    PERFORM pg_temp.eqt('n1 void', pg_temp.brief(k || 'N'), '-');
    PERFORM pg_temp.eqt('n2 unvoid', pg_temp.try_unvoid(k || 'N', 80, u), 'ok');
    PERFORM pg_temp.eqt('n3 the same rows', pg_temp.whole(k || 'N'), v_rows);
    ok := ok || 'n: a reversed collection comes back as the pair it was'::text;
  END IF;

  -- o
  PERFORM public.process_sale(p_id => k || 'O', p_shop_id => NULL, p_items => '[]'::jsonb, p_total_amount => 180,
    p_payment_method => 'CASH', p_payment_status => 'PARTIAL', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 60);
  PERFORM public.void_sale(p_id => k || 'O', p_reason => 'test', p_user_id => u);
  BEGIN
    PERFORM public.settle_sale_payment(p_sale_id => k || 'O', p_amount => 50, p_tenant_id => t, p_method => 'BANK', p_date => '2026-12-12');
    PERFORM pg_temp.eqt('o1 booked', pg_temp.brief(k || 'O'), '2026-12-12 BANK 50.00');
    PERFORM pg_temp.eqt('o2 unvoid', pg_temp.try_unvoid(k || 'O', 110, u), 'ok');
    PERFORM pg_temp.eqt('o3 both', pg_temp.brief(k || 'O'), '2026-12-10 CASH 60.00 ; 2026-12-12 BANK 50.00');
    ok := ok || 'o: money taken on a voided bill is booked and not doubled'::text;
  EXCEPTION WHEN raise_exception OR invalid_parameter_value THEN
    IF SQLERRM LIKE 'FAIL%' THEN RAISE; END IF;
    ok := ok || 'o: money on a voided bill is refused'::text;
  END;

  -- m
  PERFORM pg_temp.eqt('m audit', (SELECT count(*)::text FROM public.audit_sale_ledger(t)), '0');
  ok := ok || 'm: audit_sale_ledger quiet'::text;

  RAISE EXCEPTION 'ALL OK (rolled back): %', array_to_string(ok, ' | ');
END
$t$;
