-- ==============================================================
-- edit_sale refuses a bill that is not live, and keeps till money (20270234)
-- ==============================================================
-- One DO block ending in RAISE EXCEPTION: always rolls back. DEV only.
-- Works whether edit_sale returns void or jsonb. Figures are made up.
--   a  voided bill: refused (BILL_NOT_LIVE), bill and cash book unchanged
--   b  deleted bill: refused (BILL_NOT_LIVE), lines and stock untouched
--   c  restored (unvoid_sale) bill: edits again
--   d  cash bill with till money -> CREDIT: refused (TILL_MONEY_ON_BILL)
--   e  the same bill with paid lowered to 0 first: becomes credit
--   f  a cash bill with nothing paid -> CREDIT: as before
--   g  credit bill edited as credit: as before
--   h  a bill holding receipt money and till money -> CREDIT: refused,
--      the sentence names the till money only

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

CREATE OR REPLACE FUNCTION pg_temp.try_ed(p_id text, p_total numeric, p_paid numeric, p_method text, p_shop text,
                                          p_user uuid, p_tenant uuid) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE v_state text; v_msg text; v_hint text;
BEGIN
  PERFORM public.edit_sale(p_id => p_id, p_items => '[]'::jsonb, p_total_amount => p_total, p_payment_method => p_method,
    p_payment_status => 'PAID', p_paid_amount => p_paid, p_date => '2026-12-10', p_shop_id => p_shop,
    p_user_id => p_user, p_tenant_id => p_tenant);
  RETURN 'ok';
EXCEPTION WHEN OTHERS THEN
  GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE, v_msg = MESSAGE_TEXT, v_hint = PG_EXCEPTION_HINT;
  RETURN format('%s|%s|%s', v_state, v_hint, v_msg);
END $$;

DO $t$
DECLARE
  tag text := substr(md5(random()::text), 1, 6);
  t uuid := gen_random_uuid(); u uuid := gen_random_uuid(); k text; ok text[] := '{}'; was text;
BEGIN
  k := 'NL' || tag || '-';
  INSERT INTO public.tenants (id, name, slug) VALUES (t, 'not live test ' || tag, 'nl-test-' || tag);
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (u::text, 'test owner', t, ARRAY['OWNER']);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', u, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', u::text, true);
  INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance, is_default) VALUES (k || 'CASH', t, 'Cash', 'CASH', 0, true);
  INSERT INTO public.clients (id, tenant_id, name) VALUES (k || 'C1', t, 'client one'), (k || 'C2', t, 'client two');

  -- a: voided
  PERFORM public.process_sale(p_id => k || 'V', p_shop_id => NULL, p_items => '[]'::jsonb, p_total_amount => 300,
    p_payment_method => 'CASH', p_payment_status => 'PAID', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 300);
  PERFORM public.void_sale(k || 'V', 'test', u);
  was := pg_temp.st(k || 'V');
  PERFORM pg_temp.eqt('a voided', pg_temp.try_ed(k || 'V', 300, 300, 'CASH', NULL, u, t) || ' | ' || pg_temp.st(k || 'V'),
    'P0001|BILL_NOT_LIVE|This bill is cancelled. Restore it first, then edit. | ' || was);
  ok := ok || 'a: voided bill edit refused (BILL_NOT_LIVE), bill and cash book unchanged'::text;

  -- c: restored, then edited
  PERFORM public.unvoid_sale(k || 'V', 300, u);
  PERFORM pg_temp.eqt('c restored', pg_temp.try_ed(k || 'V', 250, 250, 'CASH', NULL, u, t) || ' | ' || pg_temp.st(k || 'V'),
    'ok | 250.00 250.00 0.00 CASH PAID | IN 250.00 POS sale (edited)');
  ok := ok || 'c: after unvoid_sale the bill edits again'::text;

  -- b: deleted
  PERFORM public.process_sale(p_id => k || 'D', p_shop_id => NULL, p_items => '[]'::jsonb, p_total_amount => 300,
    p_payment_method => 'CASH', p_payment_status => 'PAID', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 300);
  PERFORM public.delete_sale(k || 'D', t, u);
  was := pg_temp.st(k || 'D');
  PERFORM pg_temp.eqt('b deleted', pg_temp.try_ed(k || 'D', 200, 200, 'CASH', NULL, u, t) || ' | ' || pg_temp.st(k || 'D')
      || ' | ' || (SELECT (deleted_at IS NOT NULL)::text FROM public.sales WHERE id = k || 'D'),
    'P0001|BILL_NOT_LIVE|This bill was deleted. It cannot be edited. | ' || was || ' | true');
  ok := ok || 'b: deleted bill edit refused (BILL_NOT_LIVE), unchanged, still deleted'::text;

  -- d: till money -> CREDIT refused
  PERFORM public.process_sale(p_id => k || 'T', p_shop_id => k || 'C1', p_items => '[]'::jsonb, p_total_amount => 1000,
    p_payment_method => 'CASH', p_payment_status => 'PARTIAL', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 300);
  was := pg_temp.st(k || 'T');
  PERFORM pg_temp.eqt('d till to credit', pg_temp.try_ed(k || 'T', 1000, 300, 'CREDIT', k || 'C1', u, t) || ' | ' || pg_temp.st(k || 'T'),
    'P0001|TILL_MONEY_ON_BILL|' || chr(8377) || '300.00 was taken at the till for this bill. A credit bill cannot hold till money: keep it a cash bill'
    || ' (the rest stays owed), or lower paid by ' || chr(8377) || '300.00 first (it goes back to the customer), then make it credit. | ' || was);
  ok := ok || 'd: cash bill with 300 till money -> CREDIT refused (TILL_MONEY_ON_BILL); bill and its IN 300 row unchanged'::text;

  -- e: paid lowered to 0 first, then credit
  PERFORM pg_temp.eqt('e1 lower', pg_temp.try_ed(k || 'T', 1000, 0, 'CASH', k || 'C1', u, t) || ' | ' || pg_temp.st(k || 'T'),
    'ok | 1000.00 0.00 0.00 CASH UNPAID | -');
  PERFORM pg_temp.eqt('e2 credit', pg_temp.try_ed(k || 'T', 1000, 0, 'CREDIT', k || 'C1', u, t) || ' | ' || pg_temp.st(k || 'T'),
    'ok | 1000.00 0.00 0.00 CREDIT UNPAID | -');
  ok := ok || 'e: paid lowered to 0 (till row goes: change given back), then CREDIT saves'::text;

  -- f: unpaid cash -> CREDIT; g: credit edited as credit
  PERFORM public.process_sale(p_id => k || 'U', p_shop_id => k || 'C2', p_items => '[]'::jsonb, p_total_amount => 500,
    p_payment_method => 'CASH', p_payment_status => 'UNPAID', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 0);
  PERFORM pg_temp.eqt('f unpaid to credit', pg_temp.try_ed(k || 'U', 500, 0, 'CREDIT', k || 'C2', u, t) || ' | ' || pg_temp.st(k || 'U'),
    'ok | 500.00 0.00 0.00 CREDIT UNPAID | -');
  PERFORM pg_temp.eqt('g credit edit', pg_temp.try_ed(k || 'U', 400, 0, 'CREDIT', k || 'C2', u, t) || ' | ' || pg_temp.st(k || 'U'),
    'ok | 400.00 0.00 0.00 CREDIT UNPAID | -');
  ok := ok || 'f/g: an unpaid cash bill becomes credit; a credit bill edits as credit: as before'::text;

  -- h: receipt money + till money -> CREDIT: refused, names the till money only
  PERFORM public.process_sale(p_id => k || 'R', p_shop_id => k || 'C1', p_items => '[]'::jsonb, p_total_amount => 1000,
    p_payment_method => 'CASH', p_payment_status => 'PARTIAL', p_date => '2026-12-11', p_user_id => u, p_tenant_id => t, p_paid_amount => 300);
  PERFORM public.settle_client_payment(p_id => k || 'PR', p_tenant_id => t, p_client_id => k || 'C1', p_amount => 500,
    p_date => '2026-12-12', p_method => 'CASH', p_notes => NULL, p_recorded_by => u::text, p_bills => ARRAY[k || 'R']);
  was := pg_temp.st(k || 'R');
  PERFORM pg_temp.eqt('h0', was, '1000.00 800.00 500.00 CASH PARTIAL | IN 300.00 POS sale');
  PERFORM pg_temp.eqt('h receipt + till to credit', split_part(pg_temp.try_ed(k || 'R', 1000, 800, 'CREDIT', k || 'C1', u, t), '.', 1)
      || ' | ' || pg_temp.st(k || 'R'),
    'P0001|TILL_MONEY_ON_BILL|' || chr(8377) || '300 | ' || was);
  ok := ok || 'h: 300 till + 500 receipt -> CREDIT refused, sentence names the 300 till money'::text;

  RAISE EXCEPTION 'ALL OK (rolled back): %', array_to_string(ok, E'\n  ');
END
$t$;
