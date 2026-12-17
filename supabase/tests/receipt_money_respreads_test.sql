-- ==============================================================
-- Receipt money re-spreads on a bill edit, and says where (20270233)
-- ==============================================================
-- One DO block ending in RAISE EXCEPTION: always rolls back. DEV only.
-- Needs 20270227 .. 20270230 and 20270233. Figures are made up.
--   a  no receipts, no collections: as before (answer all zero)
--   b  receipt-only bill lowered: receipt shrinks, the rest is advance
--   c  mixed bill (200 till + 100 later + 500 receipt) lowered to 350:
--      own money and its cash-book rows stay, receipt 500 -> 50, 450 advance
--   d  client with another open bill: the freed money goes there first
--   e  the same edit sent again (a queued edit replayed): nothing moves
--   f  the refusal sentence names only the collection, no receipt clause
--   g  a credit bill with receipt money: the replay as before, answer says so

CREATE OR REPLACE FUNCTION pg_temp.eqt(p_label text, p_got text, p_want text) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  IF p_got IS DISTINCT FROM p_want THEN
    RAISE EXCEPTION 'FAIL %: got % want %', p_label, p_got, p_want;
  END IF;
END $$;

CREATE OR REPLACE FUNCTION pg_temp.as_user(p_user uuid) RETURNS void
LANGUAGE sql AS $$
  SELECT set_config('request.jwt.claims', json_build_object('sub', p_user, 'role', 'authenticated')::text, true),
         set_config('request.jwt.claim.sub', p_user::text, true);
$$;

-- total, paid, receipt money, status | the bill's cash-book rows
CREATE OR REPLACE FUNCTION pg_temp.st(p_id text) RETURNS text
LANGUAGE sql AS $$
  SELECT format('%s %s %s %s | %s', "totalAmount"::numeric(12,2), "paidAmount"::numeric(12,2),
           COALESCE(receipt_paid, 0)::numeric(12,2), "paymentStatus",
           (SELECT COALESCE(string_agg(format('%s %s %s', direction, amount::numeric(12,2), note), ' ; '
                     ORDER BY note, direction, amount), '-')
              FROM public.account_transactions WHERE ref_type = 'SALE' AND ref_id = p_id))
    FROM public.sales WHERE id = p_id
$$;

-- The answer, ids shortened to what follows the prefix.
CREATE OR REPLACE FUNCTION pg_temp.ans(p jsonb, p_k text) RETURNS text
LANGUAGE sql AS $$
  SELECT format('%s>%s moved %s to %s adv %s', p->>'receipt_before', p->>'receipt_after', p->>'receipt_moved',
           replace((p->'moved_to')::text, p_k, ''), p->>'advance_change')
$$;

CREATE OR REPLACE FUNCTION pg_temp.ed(p_id text, p_total numeric, p_paid numeric, p_method text, p_shop text,
                                      p_user uuid, p_tenant uuid) RETURNS jsonb
LANGUAGE sql AS $$
  SELECT public.edit_sale(p_id => p_id, p_items => '[]'::jsonb, p_total_amount => p_total, p_payment_method => p_method,
    p_payment_status => 'PAID', p_paid_amount => p_paid, p_date => '2026-12-10', p_shop_id => p_shop,
    p_user_id => p_user, p_tenant_id => p_tenant)
$$;

CREATE OR REPLACE FUNCTION pg_temp.try_ed(p_id text, p_total numeric, p_paid numeric, p_method text, p_shop text,
                                          p_user uuid, p_tenant uuid) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE v_state text; v_msg text; v_hint text;
BEGIN
  PERFORM pg_temp.ed(p_id, p_total, p_paid, p_method, p_shop, p_user, p_tenant);
  RETURN 'ok';
EXCEPTION WHEN OTHERS THEN
  GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE, v_msg = MESSAGE_TEXT, v_hint = PG_EXCEPTION_HINT;
  RETURN format('%s|%s|%s', v_state, v_hint, v_msg);
END $$;

CREATE OR REPLACE FUNCTION pg_temp.owed(p_client text) RETURNS text
LANGUAGE sql AS $$ SELECT COALESCE(outstanding_balance, 0)::numeric(12,2)::text FROM public.clients WHERE id = p_client $$;

DO $t$
DECLARE
  tag text := substr(md5(gen_random_uuid()::text), 1, 6);
  t uuid := gen_random_uuid(); u uuid := gen_random_uuid(); k text; ok text[] := '{}'; r jsonb;
  -- a bill of `total`, `till` at the counter, a receipt of `rcpt` on it, `later` collected later
  rup text;
BEGIN
  k := 'RS' || tag || '-';
  INSERT INTO public.tenants (id, name, slug) VALUES (t, 'respread test ' || tag, 'rs-test-' || tag);
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (u::text, 'test owner', t, ARRAY['OWNER']);
  PERFORM pg_temp.as_user(u);
  INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance, is_default) VALUES
    (k || 'CASH', t, 'Cash', 'CASH', 0, true), (k || 'UPI', t, 'UPI', 'UPI', 0, true);
  INSERT INTO public.clients (id, tenant_id, name) VALUES
    (k || 'C1', t, 'client one'), (k || 'C2', t, 'client two'), (k || 'C3', t, 'client three'),
    (k || 'C4', t, 'client four'), (k || 'C5', t, 'client five');

  -- a: no receipts, no collections (walk-in, and a named client): as before
  PERFORM public.process_sale(p_id => k || 'A', p_shop_id => NULL, p_items => '[]'::jsonb, p_total_amount => 1000,
    p_payment_method => 'CASH', p_payment_status => 'PAID', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 1000);
  r := pg_temp.ed(k || 'A', 800, 800, 'CASH', NULL, u, t);
  PERFORM pg_temp.eqt('a1 answer', pg_temp.ans(r, k), '0.00>0.00 moved 0.00 to [] adv 0.00');
  PERFORM pg_temp.eqt('a2 bill', pg_temp.st(k || 'A'), '800.00 800.00 0.00 PAID | IN 800.00 POS sale (edited)');
  PERFORM public.process_sale(p_id => k || 'A2', p_shop_id => k || 'C5', p_items => '[]'::jsonb, p_total_amount => 600,
    p_payment_method => 'CASH', p_payment_status => 'PARTIAL', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 200);
  r := pg_temp.ed(k || 'A2', 500, 200, 'CASH', k || 'C5', u, t);
  PERFORM pg_temp.eqt('a3 named', pg_temp.ans(r, k) || ' | ' || pg_temp.st(k || 'A2') || ' | owed ' || pg_temp.owed(k || 'C5'),
    '0.00>0.00 moved 0.00 to [] adv 0.00 | 500.00 200.00 0.00 PARTIAL | IN 200.00 POS sale | owed 300.00');
  ok := ok || 'a: no receipt money, no collections: edit as before; answer all zero'::text;

  -- b: receipt-only: bill 1000 unpaid, receipt 500 on it, edited to 300
  PERFORM public.process_sale(p_id => k || 'B', p_shop_id => k || 'C2', p_items => '[]'::jsonb, p_total_amount => 1000,
    p_payment_method => 'CASH', p_payment_status => 'UNPAID', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 0);
  PERFORM public.settle_client_payment(p_id => k || 'PB', p_tenant_id => t, p_client_id => k || 'C2', p_amount => 500,
    p_date => '2026-12-11', p_method => 'CASH', p_notes => NULL, p_recorded_by => u::text, p_bills => ARRAY[k || 'B']);
  PERFORM pg_temp.eqt('b0', pg_temp.st(k || 'B') || ' | owed ' || pg_temp.owed(k || 'C2'), '1000.00 500.00 500.00 PARTIAL | - | owed 500.00');
  r := pg_temp.ed(k || 'B', 300, 300, 'CASH', k || 'C2', u, t);
  PERFORM pg_temp.eqt('b1 answer', pg_temp.ans(r, k), '500.00>300.00 moved 200.00 to [] adv 200.00');
  PERFORM pg_temp.eqt('b2 bill, client', pg_temp.st(k || 'B') || ' | owed ' || pg_temp.owed(k || 'C2'),
    '300.00 300.00 300.00 PAID | - | owed -200.00');
  ok := ok || 'b: receipt-only 1000 -> 300: receipt 500 -> 300 on the bill, 200 is the client''s advance (owed -200); answer says so'::text;

  -- c: the Tester's R1: 200 at the till, 100 collected later, 500 receipt; edited to 350
  PERFORM public.process_sale(p_id => k || 'R1', p_shop_id => k || 'C1', p_items => '[]'::jsonb, p_total_amount => 800,
    p_payment_method => 'CASH', p_payment_status => 'PARTIAL', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 200);
  PERFORM public.settle_client_payment(p_id => k || 'P1', p_tenant_id => t, p_client_id => k || 'C1', p_amount => 500,
    p_date => '2026-12-12', p_method => 'CASH', p_notes => NULL, p_recorded_by => u::text, p_bills => ARRAY[k || 'R1']);
  UPDATE public.sales SET "paidAmount" = "paidAmount" + 100 WHERE id = k || 'R1';
  PERFORM pg_temp.eqt('c0', pg_temp.st(k || 'R1'), '800.00 800.00 500.00 PAID | IN 100.00 Collection on sale ; IN 200.00 POS sale');
  r := pg_temp.ed(k || 'R1', 350, 350, 'CASH', k || 'C1', u, t);
  PERFORM pg_temp.eqt('c1 answer', pg_temp.ans(r, k), '500.00>50.00 moved 450.00 to [] adv 450.00');
  PERFORM pg_temp.eqt('c2 own money and its rows stay', pg_temp.st(k || 'R1'),
    '350.00 350.00 50.00 PAID | IN 100.00 Collection on sale ; IN 200.00 POS sale');
  PERFORM pg_temp.eqt('c3 client', pg_temp.owed(k || 'C1'), '-450.00');
  PERFORM pg_temp.eqt('c4 receipt spread', (SELECT replace(allocated_to::text, k, '') FROM public.client_payments WHERE id = k || 'P1'),
    '[{"amount": 50.00, "sale_id": "R1"}]');
  PERFORM pg_temp.eqt('c5 invoice follows', (SELECT format('%s %s', paid_amount::numeric(12,2), payment_status)
      FROM public.invoices WHERE id = 'INV-' || k || 'R1'), '350.00 PAID');
  PERFORM pg_temp.eqt('c6 nightly audit clean', (SELECT count(*)::text FROM public.audit_sale_ledger(t)), '0');
  PERFORM pg_temp.eqt('c7 audit_log', (SELECT format('%s %s %s %s', action, metadata->>'receipt_before', metadata->>'receipt_after', metadata->>'advance_change')
      FROM public.audit_log WHERE tenant_id = t AND entity_id = k || 'R1' AND action = 'RECEIPT_MONEY_MOVED'),
    'RECEIPT_MONEY_MOVED 500.00 50.00 450.00');
  ok := ok || 'c: mixed 800 (200 till + 100 later + 500 receipt) -> 350: till and collection rows stay, receipt 500 -> 50, 450 advance; invoice 350 PAID; audit clean; audit_log line'::text;

  -- e: the same edit sent again (a queued edit replayed): nothing moves
  r := pg_temp.ed(k || 'R1', 350, 350, 'CASH', k || 'C1', u, t);
  PERFORM pg_temp.eqt('e1 answer', pg_temp.ans(r, k), '50.00>50.00 moved 0.00 to [] adv 0.00');
  PERFORM pg_temp.eqt('e2 bill', pg_temp.st(k || 'R1'), '350.00 350.00 50.00 PAID | IN 100.00 Collection on sale ; IN 200.00 POS sale');
  PERFORM pg_temp.eqt('e3 client', pg_temp.owed(k || 'C1'), '-450.00');
  PERFORM pg_temp.eqt('e4 one audit line', (SELECT count(*)::text FROM public.audit_log WHERE tenant_id = t AND entity_id = k || 'R1' AND action = 'RECEIPT_MONEY_MOVED'), '1');
  ok := ok || 'e: the same edit replayed: answer 50 > 50, nothing moved, no second audit line'::text;

  -- d: the same shape, but the client has a newer open bill of 400
  PERFORM public.process_sale(p_id => k || 'X', p_shop_id => k || 'C3', p_items => '[]'::jsonb, p_total_amount => 800,
    p_payment_method => 'CASH', p_payment_status => 'PARTIAL', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 200);
  PERFORM public.settle_client_payment(p_id => k || 'PX', p_tenant_id => t, p_client_id => k || 'C3', p_amount => 500,
    p_date => '2026-12-12', p_method => 'CASH', p_notes => NULL, p_recorded_by => u::text, p_bills => ARRAY[k || 'X']);
  UPDATE public.sales SET "paidAmount" = "paidAmount" + 100 WHERE id = k || 'X';
  PERFORM public.process_sale(p_id => k || 'Y', p_shop_id => k || 'C3', p_items => '[]'::jsonb, p_total_amount => 400,
    p_payment_method => 'CASH', p_payment_status => 'UNPAID', p_date => '2026-12-13', p_user_id => u, p_tenant_id => t, p_paid_amount => 0);
  PERFORM pg_temp.eqt('d0', pg_temp.owed(k || 'C3'), '400.00');
  r := pg_temp.ed(k || 'X', 350, 350, 'CASH', k || 'C3', u, t);
  PERFORM pg_temp.eqt('d1 answer', pg_temp.ans(r, k), '500.00>50.00 moved 450.00 to [{"amount": 400.00, "sale_id": "Y"}] adv 50.00');
  PERFORM pg_temp.eqt('d2 other bill', pg_temp.st(k || 'Y'), '400.00 400.00 400.00 PAID | -');
  PERFORM pg_temp.eqt('d3 client', pg_temp.owed(k || 'C3'), '-50.00');
  PERFORM pg_temp.eqt('d4 audit clean', (SELECT count(*)::text FROM public.audit_sale_ledger(t)), '0');
  ok := ok || 'd: another open bill of 400: 400 of the freed 450 pays it (PAID), 50 is advance; answer names the bill'::text;

  -- f: a collection still on the bill: the floor is the collection only, the sentence names only it
  PERFORM public.process_sale(p_id => k || 'F', p_shop_id => k || 'C4', p_items => '[]'::jsonb, p_total_amount => 1000,
    p_payment_method => 'CASH', p_payment_status => 'UNPAID', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 0);
  PERFORM public.settle_client_payment(p_id => k || 'PF', p_tenant_id => t, p_client_id => k || 'C4', p_amount => 500,
    p_date => '2026-12-11', p_method => 'CASH', p_notes => NULL, p_recorded_by => u::text, p_bills => ARRAY[k || 'F']);
  UPDATE public.sales SET "paidAmount" = 600 WHERE id = k || 'F';
  PERFORM pg_temp.eqt('f1 sentence', pg_temp.try_ed(k || 'F', 50, 50, 'CASH', k || 'C4', u, t),
    'P0001|PAID_BELOW_COLLECTED|PAID_BELOW_COLLECTED: ' || chr(8377) || '100.00 was collected on this bill later, more than the new total '
    || chr(8377) || '50.00. Reverse ' || chr(8377) || '50.00 of that collection first (Reverse collection on this bill), then edit.');
  r := pg_temp.ed(k || 'F', 300, 300, 'CASH', k || 'C4', u, t);
  PERFORM pg_temp.eqt('f2 receipt no floor', pg_temp.ans(r, k) || ' | ' || pg_temp.st(k || 'F'),
    '500.00>200.00 moved 300.00 to [] adv 300.00 | 300.00 300.00 200.00 PAID | IN 100.00 Collection on sale');
  ok := ok || 'f: below the 100 collection refused, sentence names only the 100 (no receipt clause); 300 saves: receipt 500 -> 200, 300 advance'::text;

  -- g: a credit bill with receipt money: the replay as before
  PERFORM public.process_sale(p_id => k || 'G', p_shop_id => k || 'C5', p_items => '[]'::jsonb, p_total_amount => 1000,
    p_payment_method => 'CREDIT', p_payment_status => 'UNPAID', p_date => '2026-12-11', p_user_id => u, p_tenant_id => t, p_paid_amount => 0);
  PERFORM public.settle_client_payment(p_id => k || 'PG', p_tenant_id => t, p_client_id => k || 'C5', p_amount => 600,
    p_date => '2026-12-12', p_method => 'CASH', p_notes => NULL, p_recorded_by => u::text, p_bills => ARRAY[k || 'G']);
  rup := pg_temp.st(k || 'G');
  r := pg_temp.ed(k || 'G', 400, 0, 'CREDIT', k || 'C5', u, t);
  PERFORM pg_temp.eqt('g1 credit', rup || ' => ' || pg_temp.ans(r, k) || ' | ' || pg_temp.st(k || 'G'),
    '1000.00 600.00 600.00 PARTIAL | - => 600.00>400.00 moved 200.00 to [{"amount": 200.00, "sale_id": "A2"}] adv 0.00 | 400.00 400.00 400.00 PAID | -');
  ok := ok || 'g: credit bill 1000 with 600 receipt -> 400: receipt 400 on it, the 200 pays the client''s older open bill A2'::text;

  RAISE EXCEPTION 'ALL OK (rolled back): %', array_to_string(ok, E'\n  ');
END
$t$;
