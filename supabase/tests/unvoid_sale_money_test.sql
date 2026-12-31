-- ==============================================================
-- Un-void: lock, keep later collections, honest status, own money (20270228)
-- ==============================================================
-- One DO block ending in RAISE EXCEPTION: always rolls back. DEV only.
-- Before the migration it fails at a (no lock); with a left out, at b1 (the
-- un-void goes through and deletes the collection); c alone fails at c2
-- (0 paid read PAID); d alone shows 'Collection on sale' for both calls.
--
--   a  the bill is read FOR UPDATE
--   b  bill 180, 60 at the till, 120 collected later, voided: un-void at 100
--      refused (PAID_BELOW_COLLECTED, nothing changed, still voided); CREDIT
--      bill with a collection refused; un-void at 150 allowed: collection
--      kept on its own date and method, bill's own row 30, PARTIAL
--   c  status follows paid: 0 -> UNPAID, 600 of 1000 -> PARTIAL, NULL -> PAID
--      at the total, 2000 of 1000 -> PAID at 1000 (kept within the total)
--   d  UPI bill voided with 0 paid, un-voided with NULL and with the total
--      (the phone's UPI retry): the bill's own money on the bill's date and
--      method, no 'Collection on sale'
--   e  a bill that was never voided: same rules (refused at 100, PARTIAL at
--      150 with the collection kept)
--   f  one unvoid_sale (no overload); the app.sale_edit mark is off after a
--      success and after a refusal

CREATE OR REPLACE FUNCTION pg_temp.eqt(p_label text, p_got text, p_want text) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  IF p_got IS DISTINCT FROM p_want THEN
    RAISE EXCEPTION 'FAIL %: got % want %', p_label, p_got, p_want;
  END IF;
END $$;

CREATE OR REPLACE FUNCTION pg_temp.rows(p_id text) RETURNS text
LANGUAGE sql AS $$
  SELECT COALESCE(string_agg(format('%s %s %s %s', date, mode, amount::numeric(12,2), note), ' ; '
           ORDER BY note, date, mode, amount), '-')
    FROM public.account_transactions WHERE ref_type = 'SALE' AND ref_id = p_id
$$;

CREATE OR REPLACE FUNCTION pg_temp.bill(p_id text) RETURNS text
LANGUAGE sql AS $$
  SELECT format('%s %s %s', "paidAmount"::numeric(12,2), "paymentStatus", CASE WHEN voided_at IS NULL THEN 'live' ELSE 'voided' END)
    FROM public.sales WHERE id = p_id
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
  v_before text;
  v_refused text := 'P0001|PAID_BELOW_COLLECTED|PAID_BELOW_COLLECTED: This bill has ' || chr(8377)
                    || '120.00 collected later; paid cannot go below that.';
BEGIN
  k := 'UV' || tag || '-';
  INSERT INTO public.tenants (id, name, slug) VALUES (t, 'unvoid test ' || tag, 'uv-test-' || tag);
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (u::text, 'test owner', t, ARRAY['OWNER']);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', u, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', u::text, true);
  INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance, is_default) VALUES
    (k || 'CASH', t, 'Cash', 'CASH', 0, true), (k || 'UPI', t, 'UPI', 'UPI', 0, true), (k || 'BANK', t, 'Bank', 'BANK', 0, true);

  -- a
  PERFORM pg_temp.eqt('a lock', (SELECT (prosrc LIKE '%FROM public.sales WHERE id = p_id FOR UPDATE;%')::text
     FROM pg_proc WHERE oid = 'public.unvoid_sale'::regproc), 'true');
  ok := ok || 'a: the bill is read FOR UPDATE'::text;

  -- b
  PERFORM public.process_sale(p_id => k || 'B', p_shop_id => NULL, p_items => '[]'::jsonb, p_total_amount => 180,
    p_payment_method => 'CASH', p_payment_status => 'PARTIAL', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 60);
  PERFORM public.settle_sale_payment(p_sale_id => k || 'B', p_amount => 120, p_tenant_id => t, p_method => 'BANK', p_date => '2026-12-12');
  PERFORM public.void_sale(p_id => k || 'B', p_reason => 'test', p_user_id => u);
  v_before := pg_temp.bill(k || 'B') || ' | ' || pg_temp.rows(k || 'B');
  PERFORM pg_temp.eqt('b1 refused', pg_temp.try_unvoid(k || 'B', 100, u), v_refused);
  PERFORM pg_temp.eqt('b2 nothing changed', pg_temp.bill(k || 'B') || ' | ' || pg_temp.rows(k || 'B'), v_before);
  PERFORM pg_temp.eqt('b3 mark off after refusal', COALESCE(current_setting('app.sale_edit', true), ''), '');
  PERFORM pg_temp.eqt('b4 allowed', pg_temp.try_unvoid(k || 'B', 150, u), 'ok');
  PERFORM pg_temp.eqt('b5 bill', pg_temp.bill(k || 'B'), '150.00 PARTIAL live');
  PERFORM pg_temp.eqt('b6 rows', pg_temp.rows(k || 'B'),
    '2026-12-12 BANK 120.00 Collection on sale ; 2026-12-10 CASH 30.00 POS sale (edited)');
  ok := ok || 'b: un-void below 120 collected refused (nothing changed, still voided); at 150 allowed, collection kept, own 30, PARTIAL'::text;

  -- c
  PERFORM public.process_sale(p_id => k || 'C0', p_shop_id => NULL, p_items => '[]'::jsonb, p_total_amount => 1000,
    p_payment_method => 'CASH', p_payment_status => 'PAID', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 1000);
  PERFORM public.void_sale(p_id => k || 'C0', p_reason => 'test', p_user_id => u);
  PERFORM pg_temp.eqt('c1 zero', pg_temp.try_unvoid(k || 'C0', 0, u), 'ok');
  PERFORM pg_temp.eqt('c2 zero bill', pg_temp.bill(k || 'C0'), '0.00 UNPAID live');
  PERFORM pg_temp.eqt('c3 zero rows', pg_temp.rows(k || 'C0'), '-');
  PERFORM public.void_sale(p_id => k || 'C0', p_reason => 'test', p_user_id => u);
  PERFORM pg_temp.eqt('c4 600', pg_temp.try_unvoid(k || 'C0', 600, u), 'ok');
  PERFORM pg_temp.eqt('c5 600 bill', pg_temp.bill(k || 'C0'), '600.00 PARTIAL live');
  PERFORM pg_temp.eqt('c6 600 rows', pg_temp.rows(k || 'C0'), '2026-12-10 CASH 600.00 POS sale (edited)');
  PERFORM public.void_sale(p_id => k || 'C0', p_reason => 'test', p_user_id => u);
  PERFORM pg_temp.eqt('c7 null', pg_temp.try_unvoid(k || 'C0', NULL, u), 'ok');
  PERFORM pg_temp.eqt('c8 null bill', pg_temp.bill(k || 'C0'), '1000.00 PAID live');
  PERFORM public.void_sale(p_id => k || 'C0', p_reason => 'test', p_user_id => u);
  PERFORM pg_temp.eqt('c9 over', pg_temp.try_unvoid(k || 'C0', 2000, u), 'ok');
  PERFORM pg_temp.eqt('c10 over bill', pg_temp.bill(k || 'C0'), '1000.00 PAID live');
  PERFORM pg_temp.eqt('c11 rows', pg_temp.rows(k || 'C0'), '2026-12-10 CASH 1000.00 POS sale (edited)');
  ok := ok || 'c: status follows paid (0 UNPAID, 600/1000 PARTIAL, NULL PAID, 2000 kept at 1000 PAID)'::text;

  -- d
  PERFORM public.process_sale(p_id => k || 'D', p_shop_id => NULL, p_items => '[]'::jsonb, p_total_amount => 180,
    p_payment_method => 'UPI', p_payment_status => 'PENDING', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 0);
  PERFORM public.void_sale(p_id => k || 'D', p_reason => 'UPI payment not received', p_user_id => u);
  PERFORM pg_temp.eqt('d1 null', pg_temp.try_unvoid(k || 'D', NULL, u), 'ok');
  PERFORM pg_temp.eqt('d2 bill', pg_temp.bill(k || 'D'), '180.00 PAID live');
  PERFORM pg_temp.eqt('d3 own money', pg_temp.rows(k || 'D'), '2026-12-10 UPI 180.00 POS sale (edited)');
  PERFORM public.process_sale(p_id => k || 'D2', p_shop_id => NULL, p_items => '[]'::jsonb, p_total_amount => 180,
    p_payment_method => 'UPI', p_payment_status => 'PENDING', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 0);
  PERFORM public.void_sale(p_id => k || 'D2', p_reason => 'UPI payment not received', p_user_id => u);
  PERFORM pg_temp.eqt('d4 phone retry', pg_temp.try_unvoid(k || 'D2', 180, u), 'ok');
  PERFORM pg_temp.eqt('d5 own money', pg_temp.bill(k || 'D2') || ' | ' || pg_temp.rows(k || 'D2'),
    '180.00 PAID live | 2026-12-10 UPI 180.00 POS sale (edited)');
  ok := ok || 'd: un-void with NULL or the total books the bill''s own money (UPI, bill date), no Collection on sale'::text;

  -- e
  PERFORM public.process_sale(p_id => k || 'E', p_shop_id => NULL, p_items => '[]'::jsonb, p_total_amount => 180,
    p_payment_method => 'CASH', p_payment_status => 'PARTIAL', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 60);
  PERFORM public.settle_sale_payment(p_sale_id => k || 'E', p_amount => 120, p_tenant_id => t, p_method => 'BANK', p_date => '2026-12-12');
  PERFORM pg_temp.eqt('e1 live refused', pg_temp.try_unvoid(k || 'E', 100, u), v_refused);
  PERFORM pg_temp.eqt('e2 live 150', pg_temp.try_unvoid(k || 'E', 150, u), 'ok');
  PERFORM pg_temp.eqt('e3 live bill', pg_temp.bill(k || 'E') || ' | ' || pg_temp.rows(k || 'E'),
    '150.00 PARTIAL live | 2026-12-12 BANK 120.00 Collection on sale ; 2026-12-10 CASH 30.00 POS sale (edited)');
  ok := ok || 'e: a bill never voided follows the same rules'::text;

  -- f
  PERFORM pg_temp.eqt('f1 one unvoid_sale', (SELECT count(*)::text FROM pg_proc
     WHERE pronamespace = 'public'::regnamespace AND proname = 'unvoid_sale'), '1');
  PERFORM pg_temp.eqt('f2 mark off', COALESCE(current_setting('app.sale_edit', true), ''), '');
  ok := ok || 'f: no overload; app.sale_edit off'::text;

  RAISE EXCEPTION 'ALL OK (rolled back): %', array_to_string(ok, ' | ');
END
$t$;
