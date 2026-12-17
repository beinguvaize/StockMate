-- ==============================================================
-- The cash book never drops money collected later (20270229)
-- ==============================================================
-- One DO block ending in RAISE EXCEPTION: always rolls back. DEV only.
-- Needs 20270225, 20270227, 20270228, 20270230 applied (case h checks their sentences
-- still come first). Before 20270229 it fails at a1 (the plain UPDATE goes
-- through and deletes the collection).
--
-- Bill 180, 60 at the till (CASH, 10 Dec), 120 collected later (BANK, 12 Dec).
--   a  plain UPDATE paid 180 -> 100: refused (P0001, PAID_BELOW_COLLECTED),
--      bill and money rows unchanged
--   b  plain UPDATE to CREDIT: refused, unchanged
--   c  plain UPDATE paid -> 150: allowed; collection kept, own row 30
--   d  a bill with no collections: plain UPDATE paid -> 0 and -> CREDIT, as before
--   e  the receipt replay's writes (app.fifo_replay on) stand aside: as before
--   f  restore (app.restoring on): stands aside, no row written or removed
--   g  deleting the bill (deleted_at): its rows go, as before
--   h  edit_sale's refund-first sentence (20270227) and unvoid_sale's refusal
--      (20270228) still come first
--   i  a raise written directly is still a collection (phone UPI confirm)
--   j  one post_sale_to_ledger, restore guard first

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

CREATE OR REPLACE FUNCTION pg_temp.state(p_id text) RETURNS text
LANGUAGE sql AS $$
  SELECT format('%s %s %s | %s', "paidAmount"::numeric(12,2), "paymentMethod", "paymentStatus", pg_temp.rows(p_id))
    FROM public.sales WHERE id = p_id
$$;

CREATE OR REPLACE FUNCTION pg_temp.try_sql(p_sql text) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE v_state text; v_msg text; v_hint text;
BEGIN
  EXECUTE p_sql;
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
  k := 'LK' || tag || '-';
  INSERT INTO public.tenants (id, name, slug) VALUES (t, 'ledger keeps test ' || tag, 'lk-test-' || tag);
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (u::text, 'test owner', t, ARRAY['OWNER']);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', u, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', u::text, true);
  INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance, is_default) VALUES
    (k || 'CASH', t, 'Cash', 'CASH', 0, true), (k || 'UPI', t, 'UPI', 'UPI', 0, true), (k || 'BANK', t, 'Bank', 'BANK', 0, true);

  PERFORM public.process_sale(p_id => k || 'A', p_shop_id => NULL, p_items => '[]'::jsonb, p_total_amount => 180,
    p_payment_method => 'CASH', p_payment_status => 'PARTIAL', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 60);
  PERFORM public.settle_sale_payment(p_sale_id => k || 'A', p_amount => 120, p_tenant_id => t, p_method => 'BANK', p_date => '2026-12-12');
  v_before := pg_temp.state(k || 'A');
  PERFORM pg_temp.eqt('a0 set up', v_before,
    '180.00 CASH PAID | 2026-12-12 BANK 120.00 Collection on sale ; 2026-12-10 CASH 60.00 POS sale');

  -- a
  PERFORM pg_temp.eqt('a1 plain lower refused',
    pg_temp.try_sql(format('UPDATE public.sales SET "paidAmount" = 100, "paymentStatus" = %L WHERE id = %L', 'PARTIAL', k || 'A')), v_refused);
  PERFORM pg_temp.eqt('a2 unchanged', pg_temp.state(k || 'A'), v_before);
  ok := ok || 'a: plain UPDATE paid 180->100 under 120 collected refused; nothing changed'::text;

  -- b
  PERFORM pg_temp.eqt('b1 plain credit refused',
    pg_temp.try_sql(format('UPDATE public.sales SET "paymentMethod" = %L WHERE id = %L', 'CREDIT', k || 'A')), v_refused);
  PERFORM pg_temp.eqt('b2 unchanged', pg_temp.state(k || 'A'), v_before);
  ok := ok || 'b: plain UPDATE to CREDIT refused; nothing changed'::text;

  -- c
  PERFORM pg_temp.eqt('c1 plain 150 allowed',
    pg_temp.try_sql(format('UPDATE public.sales SET "paidAmount" = 150, "paymentStatus" = %L WHERE id = %L', 'PARTIAL', k || 'A')), 'ok');
  PERFORM pg_temp.eqt('c2 rows', pg_temp.rows(k || 'A'),
    '2026-12-12 BANK 120.00 Collection on sale ; 2026-12-10 CASH 30.00 POS sale (edited)');
  ok := ok || 'c: plain UPDATE to 150 allowed; collection kept, own 30'::text;

  -- d
  PERFORM public.process_sale(p_id => k || 'D', p_shop_id => NULL, p_items => '[]'::jsonb, p_total_amount => 100,
    p_payment_method => 'CASH', p_payment_status => 'PAID', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 100);
  PERFORM pg_temp.eqt('d1 to zero', pg_temp.try_sql(format('UPDATE public.sales SET "paidAmount" = 0 WHERE id = %L', k || 'D')), 'ok');
  PERFORM pg_temp.eqt('d2 rows', pg_temp.rows(k || 'D'), '-');
  PERFORM pg_temp.eqt('d3 to credit', pg_temp.try_sql(format('UPDATE public.sales SET "paymentMethod" = %L WHERE id = %L', 'CREDIT', k || 'D')), 'ok');
  ok := ok || 'd: no collections: paid to 0 and to CREDIT as before'::text;

  -- e
  PERFORM public.process_sale(p_id => k || 'E', p_shop_id => NULL, p_items => '[]'::jsonb, p_total_amount => 180,
    p_payment_method => 'CASH', p_payment_status => 'PARTIAL', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 60);
  PERFORM public.settle_sale_payment(p_sale_id => k || 'E', p_amount => 120, p_tenant_id => t, p_method => 'BANK', p_date => '2026-12-12');
  PERFORM set_config('app.fifo_replay', 'on', true);
  PERFORM pg_temp.eqt('e1 replay stands aside', pg_temp.try_sql(format('UPDATE public.sales SET "paidAmount" = 100 WHERE id = %L', k || 'E')), 'ok');
  PERFORM set_config('app.fifo_replay', '', true);
  PERFORM pg_temp.eqt('e2 as before', pg_temp.rows(k || 'E'), '2026-12-10 CASH 100.00 POS sale (edited)');
  ok := ok || 'e: receipt replay writes stand aside (behaviour as before)'::text;

  -- f
  PERFORM public.process_sale(p_id => k || 'F', p_shop_id => NULL, p_items => '[]'::jsonb, p_total_amount => 180,
    p_payment_method => 'CASH', p_payment_status => 'PARTIAL', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 60);
  PERFORM public.settle_sale_payment(p_sale_id => k || 'F', p_amount => 120, p_tenant_id => t, p_method => 'BANK', p_date => '2026-12-12');
  v_before := pg_temp.rows(k || 'F');
  PERFORM set_config('app.restoring', 'on', true);
  PERFORM pg_temp.eqt('f1 restore stands aside', pg_temp.try_sql(format('UPDATE public.sales SET "paidAmount" = 0, "paymentMethod" = %L WHERE id = %L', 'CREDIT', k || 'F')), 'ok');
  PERFORM set_config('app.restoring', '', true);
  PERFORM pg_temp.eqt('f2 no row touched', pg_temp.rows(k || 'F'), v_before);
  ok := ok || 'f: restore stands aside, no money row written or removed'::text;

  -- g
  PERFORM public.process_sale(p_id => k || 'G', p_shop_id => NULL, p_items => '[]'::jsonb, p_total_amount => 180,
    p_payment_method => 'CASH', p_payment_status => 'PARTIAL', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 60);
  PERFORM public.settle_sale_payment(p_sale_id => k || 'G', p_amount => 120, p_tenant_id => t, p_method => 'BANK', p_date => '2026-12-12');
  PERFORM pg_temp.eqt('g1 delete', pg_temp.try_sql(format('UPDATE public.sales SET deleted_at = now() WHERE id = %L', k || 'G')), 'ok');
  PERFORM pg_temp.eqt('g2 rows gone', pg_temp.rows(k || 'G'), '-');
  ok := ok || 'g: deleting the bill removes its rows as before'::text;

  -- h
  PERFORM public.process_sale(p_id => k || 'H', p_shop_id => NULL, p_items => '[]'::jsonb, p_total_amount => 180,
    p_payment_method => 'CASH', p_payment_status => 'PARTIAL', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 60);
  PERFORM public.settle_sale_payment(p_sale_id => k || 'H', p_amount => 120, p_tenant_id => t, p_method => 'BANK', p_date => '2026-12-12');
  PERFORM pg_temp.eqt('h1 edit refund-first first', pg_temp.try_sql(format(
    'SELECT public.edit_sale(p_id => %L, p_items => %L::jsonb, p_total_amount => 100, p_payment_method => %L, p_payment_status => %L, p_paid_amount => 100, p_date => %L, p_user_id => %L::uuid, p_tenant_id => %L::uuid)',
    k || 'H', '[]', 'CASH', 'PARTIAL', '2026-12-10', u, t)),
    'P0001|PAID_BELOW_COLLECTED|PAID_BELOW_COLLECTED: ' || chr(8377) || '120.00 was collected on this bill later, more than the new total '
    || chr(8377) || '100.00. Reverse ' || chr(8377) || '20.00 of that collection first (Reverse collection on this bill), then edit.');
  PERFORM public.void_sale(p_id => k || 'H', p_reason => 'test', p_user_id => u);
  PERFORM pg_temp.eqt('h2 void keeps rows', pg_temp.rows(k || 'H'),
    '2026-12-12 BANK 120.00 Collection on sale ; 2026-12-10 CASH 60.00 POS sale');
  PERFORM pg_temp.eqt('h3 unvoid refused first', pg_temp.try_sql(format(
    'SELECT public.unvoid_sale(p_id => %L, p_paid_amount => 100, p_user_id => %L::uuid)', k || 'H', u)), v_refused);
  PERFORM pg_temp.eqt('h4 still voided', (SELECT (voided_at IS NOT NULL)::text FROM public.sales WHERE id = k || 'H'), 'true');
  ok := ok || 'h: edit_sale refund-first sentence and unvoid_sale refusal come first; void keeps rows'::text;

  -- i
  PERFORM public.process_sale(p_id => k || 'I', p_shop_id => NULL, p_items => '[]'::jsonb, p_total_amount => 180,
    p_payment_method => 'UPI', p_payment_status => 'PENDING', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 0);
  PERFORM pg_temp.eqt('i1 raise', pg_temp.try_sql(format('UPDATE public.sales SET "paidAmount" = 180, "paymentStatus" = %L WHERE id = %L', 'PAID', k || 'I')), 'ok');
  PERFORM pg_temp.eqt('i2 rows', pg_temp.rows(k || 'I'), '2026-12-10 UPI 180.00 Collection on sale');
  ok := ok || 'i: a direct raise (phone UPI confirm) books as before'::text;

  -- j
  PERFORM pg_temp.eqt('j one', (SELECT count(*)::text FROM pg_proc WHERE pronamespace = 'public'::regnamespace
     AND proname = 'post_sale_to_ledger'), '1');
  ok := ok || 'j: no overload'::text;

  RAISE EXCEPTION 'ALL OK (rolled back): %', array_to_string(ok, ' | ');
END
$t$;
