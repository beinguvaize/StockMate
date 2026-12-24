-- ==============================================================
-- An edit of a bill cannot undo money collected later (20270227)
-- ==============================================================
-- One DO block ending in RAISE EXCEPTION: always rolls back. DEV only.
-- Before the migration it fails at a2 (the edit goes through and deletes the
-- collection).
--
-- Bill 180, 60 paid at the till (CASH, 10 Dec), 120 collected later
-- (settle_sale_payment, BANK, 12 Dec).
--   a  paid 180 -> 100 (below the 120 collected): refused, P0001, hint
--      PAID_BELOW_COLLECTED, "Rs 120.00 collected later"; the bill, its
--      money rows, its stock moves and its invoice are exactly as before
--   b  switched to CREDIT: refused, same marker; nothing changed
--   c  the total cut below the collections (100, paid capped at 100):
--      refused with the reverse-first sentence (20270230; Rs 120 collected, total
--      Rs 100, refund Rs 20); also when the cut comes with CREDIT
--   d  paid 180 -> 150: allowed; collection stays, bill's own row 30
--   e  paid -> 120 (the bill's own money to zero): allowed; only the
--      collection is left
--   f  a raise and a date + method move: allowed; collection keeps its own
--      date and method (20270225 unchanged)
--   g  a bill with NO collections: paid to 0 and to CREDIT, as before
--   h  void with a collection: void_sale leaves every money row as it is
--      (today's behaviour, not changed here)
--   i  one edit_sale (no overload); the app.sale_edit mark is off after a
--      refusal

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

-- Everything an edit writes, as one string: the bill, its money rows, its
-- stock moves, its invoice.
CREATE OR REPLACE FUNCTION pg_temp.state(p_id text) RETURNS text
LANGUAGE sql AS $$
  SELECT format('%s|%s|%s|%s|%s|%s|%s', s."totalAmount", s."paidAmount", s."paymentMethod", s."paymentStatus",
                s.date, pg_temp.rows(p_id),
                (SELECT count(*) FROM public.movement_log m WHERE m.reason LIKE '%' || p_id || '%'))
         || '|' || COALESCE((SELECT format('%s %s %s', i.grand_total, i.paid_amount, i.payment_status)
                               FROM public.invoices i WHERE i.id = 'INV-' || p_id), '-')
    FROM public.sales s WHERE s.id = p_id
$$;

CREATE OR REPLACE FUNCTION pg_temp.try_edit(p_id text, p_total numeric, p_method text, p_paid numeric,
                                            p_date text, p_user uuid, p_tenant uuid) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE v_state text; v_msg text; v_hint text;
BEGIN
  PERFORM public.edit_sale(p_id => p_id, p_items => '[]'::jsonb, p_total_amount => p_total,
    p_payment_method => p_method, p_payment_status => 'PARTIAL', p_paid_amount => p_paid,
    p_date => p_date, p_user_id => p_user, p_tenant_id => p_tenant);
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
  k := 'KC' || tag || '-';
  INSERT INTO public.tenants (id, name, slug) VALUES (t, 'keeps coll test ' || tag, 'kc-test-' || tag);
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (u::text, 'test owner', t, ARRAY['OWNER']);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', u, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', u::text, true);
  INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance, is_default) VALUES
    (k || 'CASH', t, 'Cash', 'CASH', 0, true), (k || 'UPI', t, 'UPI', 'UPI', 0, true), (k || 'BANK', t, 'Bank', 'BANK', 0, true);

  PERFORM public.process_sale(p_id => k || 'A', p_shop_id => NULL, p_items => '[]'::jsonb, p_total_amount => 180,
    p_payment_method => 'CASH', p_payment_status => 'PARTIAL', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 60);
  PERFORM public.settle_sale_payment(p_sale_id => k || 'A', p_amount => 120, p_tenant_id => t, p_method => 'BANK', p_date => '2026-12-12');
  PERFORM pg_temp.eqt('a0 set up', pg_temp.rows(k || 'A'),
    '2026-12-12 BANK 120.00 Collection on sale ; 2026-12-10 CASH 60.00 POS sale');
  v_before := pg_temp.state(k || 'A');

  -- a
  PERFORM pg_temp.eqt('a1 refused', pg_temp.try_edit(k || 'A', 180, 'CASH', 100, '2026-12-10', u, t), v_refused);
  PERFORM pg_temp.eqt('a2 nothing changed', pg_temp.state(k || 'A'), v_before);
  ok := ok || 'a: paid 180->100 under 120 collected is refused (P0001 PAID_BELOW_COLLECTED), bill/rows/stock/invoice unchanged'::text;

  -- b
  PERFORM pg_temp.eqt('b1 credit refused', pg_temp.try_edit(k || 'A', 180, 'CREDIT', 0, '2026-12-10', u, t),
    'P0001|PAID_BELOW_COLLECTED|PAID_BELOW_COLLECTED: This bill has ' || chr(8377)
    || '120.00 collected later; paid cannot go below that and it cannot be made a credit bill.');
  PERFORM pg_temp.eqt('b2 credit at full paid refused', split_part(pg_temp.try_edit(k || 'A', 180, 'CREDIT', 180, '2026-12-10', u, t), '|', 2),
    'PAID_BELOW_COLLECTED');
  PERFORM pg_temp.eqt('b3 nothing changed', pg_temp.state(k || 'A'), v_before);
  ok := ok || 'b: switching to CREDIT is refused, even with paid kept; nothing changed'::text;

  -- c
  PERFORM pg_temp.eqt('c1 total under collections refused', pg_temp.try_edit(k || 'A', 100, 'CASH', 100, '2026-12-10', u, t),
    'P0001|PAID_BELOW_COLLECTED|PAID_BELOW_COLLECTED: ' || chr(8377) || '120.00 was collected on this bill later, more than the new total '
    || chr(8377) || '100.00. Reverse ' || chr(8377) || '20.00 of that collection first (Reverse collection on this bill), then edit.');
  PERFORM pg_temp.eqt('c1b total under collections, credit', split_part(pg_temp.try_edit(k || 'A', 100, 'CREDIT', 0, '2026-12-10', u, t), '|', 3),
    'PAID_BELOW_COLLECTED: ' || chr(8377) || '120.00 was collected on this bill later, more than the new total '
    || chr(8377) || '100.00. Reverse ' || chr(8377) || '20.00 of that collection first (Reverse collection on this bill), then edit.');
  PERFORM pg_temp.eqt('c2 nothing changed', pg_temp.state(k || 'A'), v_before);
  ok := ok || 'c: cutting the total under the collections is refused with the reverse-first sentence (20270230)'::text;

  -- d
  PERFORM pg_temp.eqt('d1 allowed', pg_temp.try_edit(k || 'A', 180, 'CASH', 150, '2026-12-10', u, t), 'ok');
  PERFORM pg_temp.eqt('d2 rows', pg_temp.rows(k || 'A'),
    '2026-12-12 BANK 120.00 Collection on sale ; 2026-12-10 CASH 30.00 POS sale (edited)');
  ok := ok || 'd: paid 180->150 is allowed; collection 120 stays, bill row 30'::text;

  -- e
  PERFORM pg_temp.eqt('e1 allowed', pg_temp.try_edit(k || 'A', 180, 'CASH', 120, '2026-12-10', u, t), 'ok');
  PERFORM pg_temp.eqt('e2 rows', pg_temp.rows(k || 'A'), '2026-12-12 BANK 120.00 Collection on sale');
  ok := ok || 'e: paid down to exactly the collections (own money 0) is allowed'::text;

  -- f
  PERFORM pg_temp.eqt('f1 allowed', pg_temp.try_edit(k || 'A', 180, 'UPI', 180, '2026-12-09', u, t), 'ok');
  PERFORM pg_temp.eqt('f2 rows', pg_temp.rows(k || 'A'),
    '2026-12-12 BANK 120.00 Collection on sale ; 2026-12-09 UPI 60.00 POS sale (edited)');
  ok := ok || 'f: a raise with a date + method move is allowed; the collection keeps its date and method'::text;

  -- g
  PERFORM public.process_sale(p_id => k || 'G', p_shop_id => NULL, p_items => '[]'::jsonb, p_total_amount => 100,
    p_payment_method => 'CASH', p_payment_status => 'PARTIAL', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 60);
  PERFORM pg_temp.eqt('g1 to zero', pg_temp.try_edit(k || 'G', 100, 'CASH', 0, '2026-12-10', u, t), 'ok');
  PERFORM pg_temp.eqt('g2 rows', pg_temp.rows(k || 'G'), '-');
  PERFORM pg_temp.eqt('g3 credit', pg_temp.try_edit(k || 'G', 100, 'CREDIT', 0, '2026-12-10', u, t), 'ok');
  ok := ok || 'g: a bill with no collections still goes to paid 0 and to CREDIT'::text;

  -- h
  PERFORM public.process_sale(p_id => k || 'H', p_shop_id => NULL, p_items => '[]'::jsonb, p_total_amount => 180,
    p_payment_method => 'CASH', p_payment_status => 'PARTIAL', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 60);
  PERFORM public.settle_sale_payment(p_sale_id => k || 'H', p_amount => 120, p_tenant_id => t, p_method => 'BANK', p_date => '2026-12-12');
  PERFORM public.void_sale(p_id => k || 'H', p_reason => 'test', p_user_id => u);
  PERFORM pg_temp.eqt('h void keeps rows', pg_temp.rows(k || 'H'),
    '2026-12-12 BANK 120.00 Collection on sale ; 2026-12-10 CASH 60.00 POS sale');
  ok := ok || 'h: void leaves the bill row and the collection row in place (unchanged behaviour)'::text;

  -- i
  PERFORM pg_temp.eqt('i1 one edit_sale', (SELECT count(*)::text FROM pg_proc
     WHERE pronamespace = 'public'::regnamespace AND proname = 'edit_sale'), '1');
  PERFORM pg_temp.eqt('i2 mark off', COALESCE(current_setting('app.sale_edit', true), ''), '');
  ok := ok || 'i: no overload; app.sale_edit is off'::text;

  RAISE EXCEPTION 'ALL OK (rolled back): %', array_to_string(ok, ' | ');
END
$t$;
