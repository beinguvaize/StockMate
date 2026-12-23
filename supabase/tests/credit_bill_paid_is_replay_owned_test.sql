-- ==============================================================
-- A client's credit bill keeps the paid the replay gives it (20270236)
-- ==============================================================
-- One DO block ending in RAISE EXCEPTION: always rolls back. DEV only.
-- Works whether edit_sale returns void or jsonb, with or without 20270233 /
-- 20270234 / 20270235. Every edit is sent twice: the second must change
-- nothing in the shop. Figures are made up.
--   a  F3: K1 credit 500 (older, unpaid), K2 credit 1000 with 300 at the
--      counter (CP-K2's money on K1 by age). K2 typed 300 (above its 0):
--      refused, nothing saved. K1 typed 300 (equal): ok. K1 typed 0 (a
--      cleared field): paid 300 kept, paid_kept 300. K2 typed 0: ok. The
--      client owes 1200 throughout.
--   b  K2's total lowered (the replay runs): the money stays on K1, owed 1100
--   c  a credit bill with a 400 receipt: typed 0 keeps 400 (paid_kept);
--      typed 1000 refused (Rs 600)
--   d  an unpaid cash bill made credit with an older receipt in the pool:
--      typed 500 refused; typed 0: the replay puts the receipt on it (200)
--   e  a credit bill of no client (walk-in): the typed paid is written, as before
--   w  what the web sends for a credit bill holding 300 (its own counter
--      money): untouched field 300, null, cleared 0, lower 100, higher 800,
--      the total lowered to 200 with the field capped to 200
--   x  a cash bill made credit, what the web sends in each state: 1000 with
--      400 at the till: untouched 400, typed 600, cleared 0, none sent, the
--      total lowered to 300: all refused (TILL_MONEY_ON_BILL), nothing saved;
--      Received 0 saved as a cash bill first, then credit: ok
--   y  500 paid in full at the till: blank field (0) saves, till row gone,
--      owed 500; the full figure typed or none sent: refused
--   z  400 till + 300 client receipt: refused for the 400; receipt money
--      only: saves, the receipt stays
--   v  200 till + 300 collected later: refused (20270227's sentence once
--      applied)
--   With 20270234 applied its own till sentence comes first (x, y, z), and y
--      with a blank field is refused too.
-- Every edit is sent twice; a refusal leaves the shop unchanged.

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

CREATE OR REPLACE FUNCTION pg_temp.kept() RETURNS text
LANGUAGE sql AS $$ SELECT COALESCE(NULLIF(current_setting('app.edit_sale_paid_kept', true), ''), '-') $$;

-- A refusal: its hint and sentence, and the shop unchanged.
CREATE OR REPLACE FUNCTION pg_temp.refused(p_id text, p_total numeric, p_paid numeric, p_shop text,
                                           p_user uuid, p_tenant uuid) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE f0 text := pg_temp.fp(p_tenant); v text;
BEGIN
  v := pg_temp.ed(p_id, p_total, p_paid, 'CREDIT', p_shop, p_user, p_tenant);
  IF pg_temp.fp(p_tenant) IS DISTINCT FROM f0 THEN
    RAISE EXCEPTION 'FAIL refusal changed the shop (%)', p_id;
  END IF;
  RETURN split_part(v, '|', 2) || ': ' || split_part(v, '|', 3);
END $$;

DO $t$
DECLARE
  tag text := substr(md5(random()::text), 1, 6);
  has227 boolean; has234 boolean; cnt text; two text;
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
  PERFORM pg_temp.eqt('a1 K2 typed 300 (above 0)', pg_temp.refused(k || 'K2', 1000, 300, k || 'C1', u, t),
    'CREDIT_PAID_IS_PAYMENTS: Money for a credit bill is recorded as a payment. Take the ' || chr(8377)
    || '300.00 on client one''s page (Collect payment), then edit the bill.');
  PERFORM pg_temp.eqt('a2 K1 typed 300 (equal)', pg_temp.ed(k || 'K1', 500, 300, 'CREDIT', k || 'C1', u, t) || ' kept ' || pg_temp.kept()
      || ' | ' || pg_temp.st(k || 'K1') || ' / ' || pg_temp.st(k || 'K2') || ' owed ' || pg_temp.owed(k || 'C1'),
    'ok kept - | ' || s || ' owed 1200.00');
  PERFORM pg_temp.eqt('a3 K1 typed 0 (cleared)', pg_temp.ed(k || 'K1', 500, 0, 'CREDIT', k || 'C1', u, t) || ' kept ' || pg_temp.kept()
      || ' | ' || pg_temp.st(k || 'K1') || ' / ' || pg_temp.st(k || 'K2') || ' owed ' || pg_temp.owed(k || 'C1'),
    'ok kept 300.00 | ' || s || ' owed 1200.00');
  PERFORM pg_temp.eqt('a4 K2 typed 0 (equal)', pg_temp.ed(k || 'K2', 1000, 0, 'CREDIT', k || 'C1', u, t) || ' kept ' || pg_temp.kept()
      || ' | ' || pg_temp.st(k || 'K1') || ' / ' || pg_temp.st(k || 'K2') || ' owed ' || pg_temp.owed(k || 'C1'),
    'ok kept - | ' || s || ' owed 1200.00');
  PERFORM pg_temp.eqt('a5 cash rows', (SELECT string_agg(format('%s %s %s', ref_id, direction, amount::numeric(12,2)), ', ')
      FROM public.account_transactions WHERE tenant_id = t), 'CP-' || k || 'K2 IN 300.00');
  ok := ok || 'a: F3 K2 typed 300 refused (take it on the client''s page), nothing saved; K1 300 equal ok; K1 0 keeps 300 (paid_kept 300); K2 0 ok; owed 1200 throughout, one cash row'::text;

  -- b: K2 total lowered: the replay runs, the counter money stays on K1
  PERFORM pg_temp.eqt('b K2 total 900', pg_temp.ed(k || 'K2', 900, 0, 'CREDIT', k || 'C1', u, t)
      || ' | ' || pg_temp.st(k || 'K1') || ' / ' || pg_temp.st(k || 'K2') || ' owed ' || pg_temp.owed(k || 'C1'),
    'ok | 500.00 300.00 0.00 CREDIT PARTIAL | - / 900.00 0.00 0.00 CREDIT UNPAID | - owed 1100.00');
  ok := ok || 'b: K2 1000 -> 900: the 300 stays on K1, K2 0, owed 1100'::text;

  -- c: a credit bill with a new receipt on it
  PERFORM public.process_sale(p_id => k || 'R', p_shop_id => k || 'C2', p_items => '[]'::jsonb, p_total_amount => 1000,
    p_payment_method => 'CREDIT', p_payment_status => 'UNPAID', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 0);
  PERFORM public.settle_client_payment(p_id => k || 'PR', p_tenant_id => t, p_client_id => k || 'C2', p_amount => 400,
    p_date => '2026-12-11', p_method => 'CASH', p_notes => NULL, p_recorded_by => u::text, p_bills => ARRAY[k || 'R']);
  PERFORM pg_temp.eqt('c typed 0', pg_temp.ed(k || 'R', 1000, 0, 'CREDIT', k || 'C2', u, t) || ' kept ' || pg_temp.kept()
      || ' | ' || pg_temp.st(k || 'R') || ' owed ' || pg_temp.owed(k || 'C2'),
    'ok kept 400.00 | 1000.00 400.00 400.00 CREDIT PARTIAL | - owed 600.00');
  PERFORM pg_temp.eqt('c typed 1000', pg_temp.refused(k || 'R', 1000, 1000, k || 'C2', u, t),
    'CREDIT_PAID_IS_PAYMENTS: Money for a credit bill is recorded as a payment. Take the ' || chr(8377)
    || '600.00 on client two''s page (Collect payment), then edit the bill.');
  ok := ok || 'c: credit bill with a 400 receipt: typed 0 keeps 400 (paid_kept 400, owed 600); typed 1000 refused (Rs 600)'::text;

  -- d: an unpaid cash bill made credit, an older receipt in the pool
  PERFORM public.process_sale(p_id => k || 'D', p_shop_id => k || 'C3', p_items => '[]'::jsonb, p_total_amount => 600,
    p_payment_method => 'CASH', p_payment_status => 'UNPAID', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 0);
  PERFORM set_config('app.restoring', 'on', true);
  INSERT INTO public.client_payments (id, tenant_id, client_id, amount, date, payment_method, notes, recorded_by)
  VALUES (k || 'OLD', t, k || 'C3', 200, '2026-12-11', 'CASH', 'old receipt', u::text);
  PERFORM set_config('app.restoring', '', true);
  PERFORM pg_temp.eqt('d typed 500', pg_temp.refused(k || 'D', 600, 500, k || 'C3', u, t),
    'CREDIT_PAID_IS_PAYMENTS: Money for a credit bill is recorded as a payment. Take the ' || chr(8377)
    || '500.00 on client three''s page (Collect payment), then edit the bill.');
  PERFORM pg_temp.eqt('d typed 0', pg_temp.ed(k || 'D', 600, 0, 'CREDIT', k || 'C3', u, t) || ' | ' || pg_temp.st(k || 'D') || ' owed ' || pg_temp.owed(k || 'C3'),
    'ok | 600.00 200.00 0.00 CREDIT PARTIAL | - owed 400.00');
  ok := ok || 'd: unpaid cash bill 600 -> credit: typed 500 refused; typed 0: paid 200 from the pool, owed 400'::text;

  -- w: what the web sends for a credit bill holding 300 (its own counter money, one bill)
  INSERT INTO public.clients (id, tenant_id, name) VALUES (k || 'C4', t, 'client four');
  PERFORM public.process_sale(p_id => k || 'WB', p_shop_id => k || 'C4', p_items => '[]'::jsonb, p_total_amount => 1000,
    p_payment_method => 'CREDIT', p_payment_status => 'PARTIAL', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 300);
  ok := ok || ('w untouched 300 : ' || pg_temp.ed(k || 'WB', 1000, 300, 'CREDIT', k || 'C4', u, t) || ' kept ' || pg_temp.kept() || ' | ' || pg_temp.st(k || 'WB') || ' owed ' || pg_temp.owed(k || 'C4'))
           || ('w null          : ' || pg_temp.ed(k || 'WB', 1000, NULL, 'CREDIT', k || 'C4', u, t) || ' kept ' || pg_temp.kept() || ' | ' || pg_temp.st(k || 'WB') || ' owed ' || pg_temp.owed(k || 'C4'))
           || ('w cleared 0     : ' || pg_temp.ed(k || 'WB', 1000, 0, 'CREDIT', k || 'C4', u, t) || ' kept ' || pg_temp.kept() || ' | ' || pg_temp.st(k || 'WB') || ' owed ' || pg_temp.owed(k || 'C4'))
           || ('w lower 100     : ' || pg_temp.ed(k || 'WB', 1000, 100, 'CREDIT', k || 'C4', u, t) || ' kept ' || pg_temp.kept() || ' | ' || pg_temp.st(k || 'WB') || ' owed ' || pg_temp.owed(k || 'C4'))
           || ('w higher 800    : ' || pg_temp.refused(k || 'WB', 1000, 800, k || 'C4', u, t))
           || ('w total 200 cap : ' || pg_temp.ed(k || 'WB', 200, 200, 'CREDIT', k || 'C4', u, t) || ' kept ' || pg_temp.kept() || ' | ' || pg_temp.st(k || 'WB') || ' owed ' || pg_temp.owed(k || 'C4'));
  PERFORM pg_temp.eqt('w table', array_to_string(ok[array_length(ok, 1) - 5 : array_length(ok, 1)], E'\n'),
    'w untouched 300 : ok kept - | 1000.00 300.00 0.00 CREDIT PARTIAL | - owed 700.00' || E'\n'
    || 'w null          : ok kept - | 1000.00 300.00 0.00 CREDIT PARTIAL | - owed 700.00' || E'\n'
    || 'w cleared 0     : ok kept 300.00 | 1000.00 300.00 0.00 CREDIT PARTIAL | - owed 700.00' || E'\n'
    || 'w lower 100     : ok kept 300.00 | 1000.00 300.00 0.00 CREDIT PARTIAL | - owed 700.00' || E'\n'
    || 'w higher 800    : CREDIT_PAID_IS_PAYMENTS: Money for a credit bill is recorded as a payment. Take the ' || chr(8377) || '500.00 on client four''s page (Collect payment), then edit the bill.' || E'\n'
    || 'w total 200 cap : ok kept - | 200.00 200.00 0.00 CREDIT PAID | - owed -100.00');

  -- x, y, z, v: a cash bill made credit while it holds money of its own
  SELECT prosrc LIKE '%20270227%', prosrc LIKE '%20270234%' INTO has227, has234
    FROM pg_proc WHERE oid = 'public.edit_sale'::regproc;
  cnt := '400.00 was already taken at the counter on this bill. A credit bill cannot hold counter money: keep the payment method as it is'
         || ' (the rest stays owed). Only if the money was given back: save the bill with Received 0 first, then make it credit.';
  two := '400.00 was taken at the till for this bill. A credit bill cannot hold till money: keep it a cash bill (the rest stays owed), or lower paid by '
         || chr(8377) || '400.00 first (it goes back to the customer), then make it credit.';
  cnt := 'TILL_MONEY_ON_BILL: ' || chr(8377) || CASE WHEN has234 THEN two ELSE cnt END;
  INSERT INTO public.clients (id, tenant_id, name)
  SELECT k || 'C' || i, t, 'client ' || i FROM generate_series(5, 9) i;
  PERFORM public.process_sale(p_id => k || 'X', p_shop_id => k || 'C5', p_items => '[]'::jsonb, p_total_amount => 1000,
    p_payment_method => 'CASH', p_payment_status => 'PARTIAL', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 400);
  PERFORM pg_temp.eqt('x untouched 400', pg_temp.refused(k || 'X', 1000, 400, k || 'C5', u, t), cnt);
  PERFORM pg_temp.eqt('x typed 600', pg_temp.refused(k || 'X', 1000, 600, k || 'C5', u, t), cnt);
  PERFORM pg_temp.eqt('x cleared 0', pg_temp.refused(k || 'X', 1000, 0, k || 'C5', u, t), cnt);
  PERFORM pg_temp.eqt('x none sent', pg_temp.refused(k || 'X', 1000, NULL, k || 'C5', u, t), cnt);
  PERFORM pg_temp.eqt('x total 300', pg_temp.refused(k || 'X', 300, 300, k || 'C5', u, t), cnt);
  PERFORM pg_temp.eqt('x two steps', pg_temp.ed(k || 'X', 1000, 0, 'CASH', k || 'C5', u, t) || ', '
      || pg_temp.ed(k || 'X', 1000, 0, 'CREDIT', k || 'C5', u, t) || ' | ' || pg_temp.st(k || 'X') || ' owed ' || pg_temp.owed(k || 'C5'),
    'ok, ok | 1000.00 0.00 0.00 CREDIT UNPAID | - owed 1000.00');
  ok := ok || 'x: cash bill 1000 with 400 till -> credit: Received 400 / 600 / 0 / none / total 300 all refused, nothing saved; Received 0 first, then credit: ok, owed 1000'::text;

  PERFORM public.process_sale(p_id => k || 'Y', p_shop_id => k || 'C6', p_items => '[]'::jsonb, p_total_amount => 500,
    p_payment_method => 'CASH', p_payment_status => 'PAID', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 500);
  PERFORM pg_temp.eqt('y typed 500', pg_temp.refused(k || 'Y', 500, 500, k || 'C6', u, t), replace(cnt, '400.00', '500.00'));
  PERFORM pg_temp.eqt('y none sent', pg_temp.refused(k || 'Y', 500, NULL, k || 'C6', u, t), replace(cnt, '400.00', '500.00'));
  IF has234 THEN
    PERFORM pg_temp.eqt('y blank', pg_temp.refused(k || 'Y', 500, 0, k || 'C6', u, t), replace(cnt, '400.00', '500.00'));
  ELSE
    PERFORM pg_temp.eqt('y blank', pg_temp.ed(k || 'Y', 500, 0, 'CREDIT', k || 'C6', u, t) || ' | ' || pg_temp.st(k || 'Y') || ' owed ' || pg_temp.owed(k || 'C6'),
      'ok | 500.00 0.00 0.00 CREDIT UNPAID | - owed 500.00');
  END IF;
  ok := ok || ('y: 500 paid in full at the till -> credit: typed 500 / none refused; blank (0): ' || CASE WHEN has234 THEN 'refused (20270234)' ELSE 'ok, till row gone, owed 500' END);

  PERFORM public.process_sale(p_id => k || 'Z', p_shop_id => k || 'C7', p_items => '[]'::jsonb, p_total_amount => 1000,
    p_payment_method => 'CASH', p_payment_status => 'PARTIAL', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 400);
  PERFORM public.settle_client_payment(p_id => k || 'PZ', p_tenant_id => t, p_client_id => k || 'C7', p_amount => 300,
    p_date => '2026-12-11', p_method => 'CASH', p_notes => NULL, p_recorded_by => u::text, p_bills => ARRAY[k || 'Z']);
  PERFORM pg_temp.eqt('z untouched 700', pg_temp.refused(k || 'Z', 1000, 700, k || 'C7', u, t), cnt);
  PERFORM pg_temp.eqt('z cleared 0', pg_temp.refused(k || 'Z', 1000, 0, k || 'C7', u, t), cnt);
  PERFORM public.process_sale(p_id => k || 'Z2', p_shop_id => k || 'C8', p_items => '[]'::jsonb, p_total_amount => 1000,
    p_payment_method => 'CASH', p_payment_status => 'UNPAID', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 0);
  PERFORM public.settle_client_payment(p_id => k || 'PZ2', p_tenant_id => t, p_client_id => k || 'C8', p_amount => 300,
    p_date => '2026-12-11', p_method => 'CASH', p_notes => NULL, p_recorded_by => u::text, p_bills => ARRAY[k || 'Z2']);
  PERFORM pg_temp.eqt('z receipt only', pg_temp.ed(k || 'Z2', 1000, 300, 'CREDIT', k || 'C8', u, t) || ' | ' || pg_temp.st(k || 'Z2') || ' owed ' || pg_temp.owed(k || 'C8'),
    'ok | 1000.00 300.00 300.00 CREDIT PARTIAL | - owed 700.00');
  ok := ok || 'z: 400 till + 300 receipt -> credit: refused for the 400; receipt money only: saves, receipt stays, owed 700'::text;

  PERFORM public.process_sale(p_id => k || 'V', p_shop_id => k || 'C9', p_items => '[]'::jsonb, p_total_amount => 1000,
    p_payment_method => 'CASH', p_payment_status => 'PARTIAL', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 200);
  UPDATE public.sales SET "paidAmount" = "paidAmount" + 300 WHERE id = k || 'V';
  s := pg_temp.refused(k || 'V', 1000, 500, k || 'C9', u, t);
  IF has227 THEN
    PERFORM pg_temp.eqt('v', split_part(s, ':', 1), 'PAID_BELOW_COLLECTED');
  ELSE
    PERFORM pg_temp.eqt('v', s, 'TILL_MONEY_ON_BILL: ' || chr(8377) || '500.00 was already collected on this bill. A credit bill cannot hold counter money:'
      || ' keep the payment method as it is (the rest stays owed).');
  END IF;
  ok := ok || ('v: 200 till + 300 collected later -> credit: ' || s);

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
