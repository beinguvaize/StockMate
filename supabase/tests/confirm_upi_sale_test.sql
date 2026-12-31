-- ==============================================================
-- confirm_upi_sale (20270226)
-- ==============================================================
-- One DO block ending in RAISE EXCEPTION: always rolls back. DEV only.
-- Before the migration it fails at a1 (no such function).
--
--   a0 TODAY: the phone's direct UPDATE (old builds) books the bill's own UPI
--      money as a 'Collection on sale', and keeps doing so (unchanged)
--   a  confirm_upi_sale: the money appears ONCE, as the bill's own UPI row on
--      the bill's date ('POS sale (edited)'), never as a collection
--   b  a second confirm (queue resend / second tap) writes nothing
--   c  an old build's direct UPDATE after the confirm writes nothing more
--   d  a real collection taken before the confirm keeps its own row; the
--      confirm books only the rest of the bill
--   e  refused: voided bill, deleted bill, CASH bill, another shop's bill,
--      a login that may not sell (INVENTORY role)
--   f  the mark is off again after it returns; one function, SECURITY DEFINER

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

CREATE OR REPLACE FUNCTION pg_temp.as_user(p_user uuid) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('sub', p_user, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', p_user::text, true);
END $$;

-- The phone's unconfirmed UPI bill: saved unpaid (add_sale_screen sends
-- paid 0 while the payment is not yet confirmed).
CREATE OR REPLACE FUNCTION pg_temp.upi_bill(p_id text, p_t uuid, p_u uuid, p_total numeric) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  PERFORM public.process_sale(p_id => p_id, p_shop_id => NULL, p_items => '[]'::jsonb, p_total_amount => p_total,
    p_payment_method => 'UPI', p_payment_status => 'PENDING', p_date => '2026-12-10', p_user_id => p_u,
    p_tenant_id => p_t, p_paid_amount => 0);
END $$;

DO $t$
DECLARE
  tag text := substr(md5(gen_random_uuid()::text), 1, 6);
  t uuid := gen_random_uuid(); u uuid := gen_random_uuid(); inv uuid := gen_random_uuid();
  t2 uuid := gen_random_uuid(); u2 uuid := gen_random_uuid();
  k text; r jsonb; ok text[] := '{}'; before text; after text; err text;
BEGIN
  k := 'UPI' || tag || '-';
  INSERT INTO public.tenants (id, name, slug) VALUES (t, 'upi test ' || tag, 'upi-test-' || tag),
                                                    (t2, 'upi other ' || tag, 'upi-other-' || tag);
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES
    (u::text, 'test owner', t, ARRAY['OWNER']),
    (inv::text, 'stock only', t, ARRAY['INVENTORY']),
    (u2::text, 'other owner', t2, ARRAY['OWNER']);
  INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance, is_default) VALUES
    (k || 'CASH', t, 'Cash', 'CASH', 0, true), (k || 'UPI', t, 'UPI', 'UPI', 0, true), (k || 'BANK', t, 'Bank', 'BANK', 0, true);
  PERFORM pg_temp.as_user(u);

  -- a0 today
  PERFORM pg_temp.upi_bill(k || 'OLD', t, u, 180);
  PERFORM pg_temp.eqt('a0 unpaid bill posts nothing', pg_temp.rows(k || 'OLD'), '-');
  UPDATE public.sales SET "paymentStatus" = 'PAID', "paidAmount" = 180 WHERE id = k || 'OLD';
  before := pg_temp.rows(k || 'OLD');
  PERFORM pg_temp.eqt('a0 direct update = a collection', before, '2026-12-10 UPI 180.00 Collection on sale');
  ok := ok || ('a0 today (phone direct update, still what old builds do): ' || before);

  -- a
  PERFORM pg_temp.upi_bill(k || 'A', t, u, 180);
  r := public.confirm_upi_sale(k || 'A');
  after := pg_temp.rows(k || 'A');
  PERFORM pg_temp.eqt('a1 once, as the bill''s own UPI money', after, '2026-12-10 UPI 180.00 POS sale (edited)');
  PERFORM pg_temp.eqt('a2 changed', r ->> 'changed', 'true');
  PERFORM pg_temp.eqt('a3 bill paid', (SELECT "paymentStatus" || ' ' || "paidAmount"::numeric(12,2) FROM public.sales WHERE id = k || 'A'), 'PAID 180.00');
  ok := ok || ('a confirm_upi_sale: ' || after);

  -- b
  r := public.confirm_upi_sale(k || 'A');
  PERFORM pg_temp.eqt('b1 second confirm is a no-op', r ->> 'changed', 'false');
  PERFORM pg_temp.eqt('b2 rows unchanged', pg_temp.rows(k || 'A'), after);
  ok := ok || 'b second confirm: nothing written'::text;

  -- c
  UPDATE public.sales SET "paymentStatus" = 'PAID', "paidAmount" = 180 WHERE id = k || 'A';
  PERFORM pg_temp.eqt('c old build after confirm', pg_temp.rows(k || 'A'), after);
  ok := ok || 'c old build direct update after the confirm: nothing more'::text;

  -- d
  PERFORM pg_temp.upi_bill(k || 'D', t, u, 180);
  PERFORM public.settle_sale_payment(p_sale_id => k || 'D', p_amount => 50, p_tenant_id => t, p_method => 'CASH', p_date => '2026-12-11');
  before := pg_temp.rows(k || 'D');
  PERFORM public.confirm_upi_sale(k || 'D');
  after := pg_temp.rows(k || 'D');
  PERFORM pg_temp.eqt('d real collection kept, rest is the bill''s',
    after, '2026-12-11 CASH 50.00 Collection on sale ; 2026-12-10 UPI 130.00 POS sale (edited)');
  ok := ok || ('d with a real 50 collection first: ' || before || '  ->  ' || after);

  -- e
  PERFORM pg_temp.upi_bill(k || 'V', t, u, 90);
  UPDATE public.sales SET voided_at = now() WHERE id = k || 'V';
  BEGIN PERFORM public.confirm_upi_sale(k || 'V'); err := 'none';
  EXCEPTION WHEN OTHERS THEN err := SQLSTATE; END;
  PERFORM pg_temp.eqt('e1 voided refused', err, '22023');

  PERFORM pg_temp.upi_bill(k || 'X', t, u, 90);
  UPDATE public.sales SET deleted_at = now() WHERE id = k || 'X';
  BEGIN PERFORM public.confirm_upi_sale(k || 'X'); err := 'none';
  EXCEPTION WHEN OTHERS THEN err := SQLSTATE; END;
  PERFORM pg_temp.eqt('e2 deleted refused', err, '22023');

  PERFORM public.process_sale(p_id => k || 'C', p_shop_id => NULL, p_items => '[]'::jsonb, p_total_amount => 90,
    p_payment_method => 'CASH', p_payment_status => 'PENDING', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 0);
  BEGIN PERFORM public.confirm_upi_sale(k || 'C'); err := 'none';
  EXCEPTION WHEN OTHERS THEN err := SQLSTATE; END;
  PERFORM pg_temp.eqt('e3 cash bill refused', err, '22023');

  PERFORM pg_temp.upi_bill(k || 'O', t, u, 90);
  PERFORM pg_temp.as_user(u2);
  BEGIN PERFORM public.confirm_upi_sale(k || 'O'); err := 'none';
  EXCEPTION WHEN OTHERS THEN err := SQLSTATE; END;
  PERFORM pg_temp.eqt('e4 another shop: not found', err, 'P0002');

  PERFORM pg_temp.as_user(inv);
  BEGIN PERFORM public.confirm_upi_sale(k || 'O'); err := 'none';
  EXCEPTION WHEN OTHERS THEN err := SQLSTATE; END;
  PERFORM pg_temp.eqt('e5 stock-only login refused', err, '42501');
  PERFORM pg_temp.eqt('e6 nothing written by refusals', pg_temp.rows(k || 'O'), '-');
  PERFORM pg_temp.as_user(u);
  ok := ok || 'e refused: voided, deleted, cash bill, another shop, a login that may not sell'::text;

  -- f
  PERFORM pg_temp.eqt('f1 mark off', COALESCE(current_setting('app.sale_edit', true), ''), '');
  PERFORM pg_temp.eqt('f2 one function, definer',
    (SELECT count(*) || ' ' || bool_and(prosecdef) FROM pg_proc WHERE proname = 'confirm_upi_sale'), '1 true');
  ok := ok || 'f mark off after; one SECURITY DEFINER function'::text;

  RAISE EXCEPTION 'ALL OK (rolled back): %', array_to_string(ok, ' | ');
END $t$;
