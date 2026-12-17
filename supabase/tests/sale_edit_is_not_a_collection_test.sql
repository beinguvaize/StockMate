-- ==============================================================
-- An edit of a bill is not a collection (20270225)
-- ==============================================================
-- One DO block ending in RAISE EXCEPTION: always rolls back. DEV only.
-- Before the migration it fails at a1.
--
--   a  edit_sale raises paid 60 -> 180 (same date, same method): no
--      'Collection on sale' row; one 'POS sale (edited)' row of 180 on the
--      bill's date and method. Then a date + method edit moves ALL of it.
--   b  a genuine walk-in collection (settle_sale_payment, BANK, its own
--      date) is still booked as 'Collection on sale' and stays on its own
--      date and method when the bill's date / method is edited later
--   c  a raise of paid money written directly (not through edit_sale) is
--      still a collection, as before
--   d  the mark is off again after edit_sale returns
--   e  restore: with app.restoring on, a bill is put back with no money row
--   f  one edit_sale, one post_sale_to_ledger (no overload)

CREATE OR REPLACE FUNCTION pg_temp.eqt(p_label text, p_got text, p_want text) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  IF p_got IS DISTINCT FROM p_want THEN
    RAISE EXCEPTION 'FAIL %: got % want %', p_label, p_got, p_want;
  END IF;
END $$;

-- The bill's money rows: date mode amount note, in a fixed order.
CREATE OR REPLACE FUNCTION pg_temp.rows(p_id text) RETURNS text
LANGUAGE sql AS $$
  SELECT COALESCE(string_agg(format('%s %s %s %s', date, mode, amount::numeric(12,2), note), ' ; '
           ORDER BY note, date, mode, amount), '-')
    FROM public.account_transactions WHERE ref_type = 'SALE' AND ref_id = p_id
$$;

DO $t$
DECLARE
  tag text := substr(md5(gen_random_uuid()::text), 1, 6);
  t uuid := gen_random_uuid(); u uuid := gen_random_uuid(); k text; ok text[] := '{}';
BEGIN
  k := 'SE' || tag || '-';
  INSERT INTO public.tenants (id, name, slug) VALUES (t, 'sale edit test ' || tag, 'se-test-' || tag);
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (u::text, 'test owner', t, ARRAY['OWNER']);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', u, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', u::text, true);
  INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance, is_default) VALUES
    (k || 'CASH', t, 'Cash', 'CASH', 0, true), (k || 'UPI', t, 'UPI', 'UPI', 0, true), (k || 'BANK', t, 'Bank', 'BANK', 0, true);

  -- a
  PERFORM public.process_sale(p_id => k || 'A', p_shop_id => NULL, p_items => '[]'::jsonb, p_total_amount => 180,
    p_payment_method => 'CASH', p_payment_status => 'PARTIAL', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 60);
  PERFORM pg_temp.eqt('a0 sale', pg_temp.rows(k || 'A'), '2026-12-10 CASH 60.00 POS sale');
  PERFORM public.edit_sale(p_id => k || 'A', p_items => '[]'::jsonb, p_total_amount => 180, p_payment_method => 'CASH',
    p_payment_status => 'PAID', p_paid_amount => 180, p_date => '2026-12-10', p_user_id => u, p_tenant_id => t);
  PERFORM pg_temp.eqt('a1 raise is a repost', pg_temp.rows(k || 'A'), '2026-12-10 CASH 180.00 POS sale (edited)');
  PERFORM public.edit_sale(p_id => k || 'A', p_items => '[]'::jsonb, p_total_amount => 180, p_payment_method => 'UPI',
    p_payment_status => 'PAID', p_paid_amount => 180, p_date => '2026-12-08', p_user_id => u, p_tenant_id => t);
  PERFORM pg_temp.eqt('a2 all of it moves', pg_temp.rows(k || 'A'), '2026-12-08 UPI 180.00 POS sale (edited)');
  ok := ok || 'a: edit raising paid 60->180 books one 180 row on the bill; a later date+method edit moves all 180'::text;

  -- b
  PERFORM public.process_sale(p_id => k || 'B', p_shop_id => NULL, p_items => '[]'::jsonb, p_total_amount => 180,
    p_payment_method => 'CASH', p_payment_status => 'PARTIAL', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 60);
  PERFORM public.settle_sale_payment(p_sale_id => k || 'B', p_amount => 120, p_tenant_id => t, p_method => 'BANK', p_date => '2026-12-12');
  PERFORM pg_temp.eqt('b1 collection booked', pg_temp.rows(k || 'B'),
    '2026-12-12 BANK 120.00 Collection on sale ; 2026-12-10 CASH 60.00 POS sale');
  PERFORM public.edit_sale(p_id => k || 'B', p_items => '[]'::jsonb, p_total_amount => 180, p_payment_method => 'UPI',
    p_payment_status => 'PAID', p_paid_amount => 180, p_date => '2026-12-09', p_user_id => u, p_tenant_id => t);
  PERFORM pg_temp.eqt('b2 collection stays, bill moves', pg_temp.rows(k || 'B'),
    '2026-12-12 BANK 120.00 Collection on sale ; 2026-12-09 UPI 60.00 POS sale (edited)');
  ok := ok || 'b: a real walk-in collection keeps its own date and method through a later bill edit'::text;

  -- c
  PERFORM public.process_sale(p_id => k || 'C', p_shop_id => NULL, p_items => '[]'::jsonb, p_total_amount => 100,
    p_payment_method => 'CASH', p_payment_status => 'PARTIAL', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 40);
  UPDATE public.sales SET "paidAmount" = 100, "lastPaymentDate" = '2026-12-11' WHERE id = k || 'C';
  PERFORM pg_temp.eqt('c direct raise', pg_temp.rows(k || 'C'),
    '2026-12-11 CASH 60.00 Collection on sale ; 2026-12-10 CASH 40.00 POS sale');
  ok := ok || 'c: a raise written outside edit_sale is still a collection'::text;

  -- d
  PERFORM pg_temp.eqt('d mark off', COALESCE(current_setting('app.sale_edit', true), ''), '');
  ok := ok || 'd: the mark is off after edit_sale'::text;

  -- e
  PERFORM set_config('app.restoring', 'on', true);
  INSERT INTO public.sales (id, tenant_id, date, "totalAmount", "paidAmount", "paymentMethod", "paymentStatus", items)
  VALUES (k || 'E', t, '2026-12-01', 50, 50, 'CASH', 'PAID', '[]'::jsonb);
  PERFORM set_config('app.restoring', '', true);
  PERFORM pg_temp.eqt('e restore', pg_temp.rows(k || 'E'), '-');
  ok := ok || 'e: restore puts a bill back with no money row (trigger stands aside)'::text;

  -- f
  PERFORM pg_temp.eqt('f one of each', (SELECT string_agg(proname || ':' || n, ',' ORDER BY proname) FROM
     (SELECT proname, count(*) n FROM pg_proc WHERE pronamespace = 'public'::regnamespace
       AND proname IN ('edit_sale', 'post_sale_to_ledger') GROUP BY 1) x),
     'edit_sale:1,post_sale_to_ledger:1');
  ok := ok || 'f: no overloads'::text;

  RAISE EXCEPTION 'ALL OK (rolled back): %', array_to_string(ok, ' | ');
END
$t$;
