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

-- The whole shop's money, ids and times left out: bills, cash-book rows,
-- receipt allocations, client balances.
CREATE OR REPLACE FUNCTION pg_temp.fp(p_tenant uuid) RETURNS text
LANGUAGE sql AS $$
  SELECT concat_ws(' || ',
    (SELECT string_agg(format('%s %s/%s/%s %s %s', id, "totalAmount"::numeric(12,2), "paidAmount"::numeric(12,2),
              COALESCE(receipt_paid, 0)::numeric(12,2), "paymentStatus", "paymentMethod"), ', ' ORDER BY id)
       FROM public.sales WHERE tenant_id = p_tenant),
    (SELECT string_agg(format('%s %s %s %s %s', ref_id, direction, amount::numeric(12,2), mode, note), ', '
              ORDER BY ref_id, note, direction, amount)
       FROM public.account_transactions WHERE tenant_id = p_tenant),
    (SELECT string_agg(format('%s %s', id, allocated_to), ', ' ORDER BY id)
       FROM public.client_payments WHERE tenant_id = p_tenant AND deleted_at IS NULL),
    (SELECT string_agg(format('%s %s', id, COALESCE(outstanding_balance, 0)::numeric(12,2)), ', ' ORDER BY id)
       FROM public.clients WHERE tenant_id = p_tenant))
$$;

-- Every edit is sent twice (a queued edit replayed, or Save pressed again):
-- the second must change nothing anywhere in the shop, and its answer must
-- say nothing moved. The first answer is returned.
CREATE OR REPLACE FUNCTION pg_temp.ed(p_id text, p_total numeric, p_paid numeric, p_method text, p_shop text,
                                      p_user uuid, p_tenant uuid) RETURNS jsonb
LANGUAGE plpgsql AS $$
DECLARE r jsonb; r2 jsonb; f1 text; f2 text;
BEGIN
  r := public.edit_sale(p_id => p_id, p_items => '[]'::jsonb, p_total_amount => p_total, p_payment_method => p_method,
    p_payment_status => 'PAID', p_paid_amount => p_paid, p_date => '2026-12-10', p_shop_id => p_shop,
    p_user_id => p_user, p_tenant_id => p_tenant);
  f1 := pg_temp.fp(p_tenant);
  r2 := public.edit_sale(p_id => p_id, p_items => '[]'::jsonb, p_total_amount => p_total, p_payment_method => p_method,
    p_payment_status => 'PAID', p_paid_amount => p_paid, p_date => '2026-12-10', p_shop_id => p_shop,
    p_user_id => p_user, p_tenant_id => p_tenant);
  f2 := pg_temp.fp(p_tenant);
  IF f1 IS DISTINCT FROM f2 THEN
    RAISE EXCEPTION 'FAIL not idempotent (% total % paid %): after 1st % | after 2nd %', p_id, p_total, p_paid, f1, f2;
  END IF;
  IF COALESCE((r2->>'receipt_moved')::numeric, 0) <> 0 OR COALESCE((r2->>'own_reduced')::numeric, 0) <> 0
     OR COALESCE((r2->>'own_added')::numeric, 0) <> 0 OR COALESCE((r2->>'advance_change')::numeric, 0) <> 0 THEN
    RAISE EXCEPTION 'FAIL second answer not quiet (%): %', p_id, r2;
  END IF;
  RETURN r;
END $$;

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

CREATE OR REPLACE FUNCTION pg_temp.own(p jsonb) RETURNS text
LANGUAGE sql AS $f$
  SELECT format('own %s>%s cut %s add %s', (p->>'own_before')::numeric(12,2), (p->>'own_after')::numeric(12,2),
                (p->>'own_reduced')::numeric(12,2), (p->>'own_added')::numeric(12,2))
$f$;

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
    (k || 'C4', t, 'client four'), (k || 'C5', t, 'client five'),
    (k || 'C6', t, 'client six'), (k || 'C7', t, 'client seven'), (k || 'C8', t, 'client eight'),
    (k || 'C9', t, 'client nine'), (k || 'C10', t, 'client ten'), (k || 'C11', t, 'client eleven'),
    (k || 'C12', t, 'client twelve');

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


  -- Typed paid on a bill holding receipt money (Director's rule). Each bill:
  -- a named client of its own; 'mk' = sale + receipt (+ till at the sale).
  -- h: Tester 1: 800 fully paid (300 till + 500 receipt), raised to 1000 with paid 1000 -> 200 new till money
  PERFORM public.process_sale(p_id => k || 'H', p_shop_id => k || 'C6', p_items => '[]'::jsonb, p_total_amount => 800,
    p_payment_method => 'CASH', p_payment_status => 'PARTIAL', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 300);
  PERFORM public.settle_client_payment(p_id => k || 'PH', p_tenant_id => t, p_client_id => k || 'C6', p_amount => 500,
    p_date => '2026-12-11', p_method => 'CASH', p_notes => NULL, p_recorded_by => u::text, p_bills => ARRAY[k || 'H']);
  r := pg_temp.ed(k || 'H', 1000, 1000, 'CASH', k || 'C6', u, t);
  PERFORM pg_temp.eqt('h tester 1', pg_temp.own(r) || ' | ' || pg_temp.st(k || 'H') || ' | owed ' || pg_temp.owed(k || 'C6'),
    'own 300.00>500.00 cut 0.00 add 200.00 | 1000.00 1000.00 500.00 PAID | IN 500.00 POS sale (edited) | owed 0.00');
  ok := ok || 'h: 800 paid (300 till + 500 receipt) -> 1000 with paid 1000: 200 new till money, paid 1000, receipt stays 500'::text;

  -- i: Tester 2: part paid 1000 (300 till + 500 receipt = 800), paid typed lower to 600 -> till 100
  PERFORM public.process_sale(p_id => k || 'I', p_shop_id => k || 'C7', p_items => '[]'::jsonb, p_total_amount => 1000,
    p_payment_method => 'CASH', p_payment_status => 'PARTIAL', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 300);
  PERFORM public.settle_client_payment(p_id => k || 'PI', p_tenant_id => t, p_client_id => k || 'C7', p_amount => 500,
    p_date => '2026-12-11', p_method => 'CASH', p_notes => NULL, p_recorded_by => u::text, p_bills => ARRAY[k || 'I']);
  r := pg_temp.ed(k || 'I', 1000, 600, 'CASH', k || 'C7', u, t);
  PERFORM pg_temp.eqt('i tester 2', pg_temp.own(r) || ' | ' || pg_temp.st(k || 'I') || ' | owed ' || pg_temp.owed(k || 'C7'),
    'own 300.00>100.00 cut 200.00 add 0.00 | 1000.00 600.00 500.00 PARTIAL | IN 100.00 POS sale (edited) | owed 400.00');
  -- i2: typed higher on the same part-paid bill: 900 -> till 400
  r := pg_temp.ed(k || 'I', 1000, 900, 'CASH', k || 'C7', u, t);
  PERFORM pg_temp.eqt('i2 higher', pg_temp.own(r) || ' | ' || pg_temp.st(k || 'I'),
    'own 100.00>400.00 cut 0.00 add 300.00 | 1000.00 900.00 500.00 PARTIAL | IN 400.00 POS sale (edited)');
  -- i3: no paid sent (blank): own money stays
  r := pg_temp.ed(k || 'I', 1000, NULL, 'CASH', k || 'C7', u, t);
  PERFORM pg_temp.eqt('i3 blank', pg_temp.own(r) || ' | ' || pg_temp.st(k || 'I'),
    'own 400.00>400.00 cut 0.00 add 0.00 | 1000.00 900.00 500.00 PARTIAL | IN 400.00 POS sale (edited)');
  -- i4: typed below the receipt money: the till gives way to 0, receipt money is not cut by
  -- typing (it stays on the bill: paid 500); receipt_filled says the bill shows 300 more than typed
  r := pg_temp.ed(k || 'I', 1000, 200, 'CASH', k || 'C7', u, t);
  PERFORM pg_temp.eqt('i4 below receipt', pg_temp.own(r) || ' filled ' || (r->>'receipt_filled') || ' | ' || pg_temp.st(k || 'I'),
    'own 400.00>0.00 cut 400.00 add 0.00 filled 300.00 | 1000.00 500.00 500.00 PARTIAL | -');
  ok := ok || 'i: part paid 800 (300 till + 500 receipt): typed 600 -> till 100; typed 900 -> till 400; blank keeps; typed 200 -> till 0, receipt 500 stays (paid 500, receipt_filled 300)'::text;

  -- j: typed lower than the later collection: refused
  PERFORM public.process_sale(p_id => k || 'J', p_shop_id => k || 'C8', p_items => '[]'::jsonb, p_total_amount => 1000,
    p_payment_method => 'CASH', p_payment_status => 'PARTIAL', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 200);
  PERFORM public.settle_client_payment(p_id => k || 'PJ', p_tenant_id => t, p_client_id => k || 'C8', p_amount => 500,
    p_date => '2026-12-11', p_method => 'CASH', p_notes => NULL, p_recorded_by => u::text, p_bills => ARRAY[k || 'J']);
  UPDATE public.sales SET "paidAmount" = "paidAmount" + 100 WHERE id = k || 'J';
  r := pg_temp.ed(k || 'J', 1000, 650, 'CASH', k || 'C8', u, t);
  PERFORM pg_temp.eqt('j1 till gives way first', pg_temp.own(r) || ' | ' || pg_temp.st(k || 'J'),
    'own 300.00>150.00 cut 150.00 add 0.00 | 1000.00 650.00 500.00 PARTIAL | IN 100.00 Collection on sale ; IN 50.00 POS sale (edited)');
  PERFORM pg_temp.eqt('j2 below collection', pg_temp.try_ed(k || 'J', 1000, 50, 'CASH', k || 'C8', u, t),
    'P0001|PAID_BELOW_COLLECTED|PAID_BELOW_COLLECTED: This bill has ' || chr(8377) || '100.00 collected later; paid cannot go below that.');
  r := pg_temp.ed(k || 'J', 1000, 550, 'CASH', k || 'C8', u, t);
  PERFORM pg_temp.eqt('j3 till to 0, collection stays', pg_temp.own(r) || ' | ' || pg_temp.st(k || 'J'),
    'own 150.00>100.00 cut 50.00 add 0.00 | 1000.00 600.00 500.00 PARTIAL | IN 100.00 Collection on sale');
  ok := ok || 'j: 200 till + 100 later + 500 receipt: typed 650 -> till 50, collection stays; typed 50 refused (below the 100 collected); typed 550 -> till 0, paid 600'::text;

  -- k: own money above the new total (own 300, total 250): till cut to 250, 50 back, all receipt money moves off
  PERFORM public.process_sale(p_id => k || 'K', p_shop_id => k || 'C9', p_items => '[]'::jsonb, p_total_amount => 800,
    p_payment_method => 'CASH', p_payment_status => 'PARTIAL', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 300);
  PERFORM public.settle_client_payment(p_id => k || 'PK', p_tenant_id => t, p_client_id => k || 'C9', p_amount => 500,
    p_date => '2026-12-11', p_method => 'CASH', p_notes => NULL, p_recorded_by => u::text, p_bills => ARRAY[k || 'K']);
  r := pg_temp.ed(k || 'K', 250, 250, 'CASH', k || 'C9', u, t);
  PERFORM pg_temp.eqt('k own above total', pg_temp.own(r) || ' | ' || pg_temp.ans(r, k) || ' | ' || pg_temp.st(k || 'K') || ' | owed ' || pg_temp.owed(k || 'C9'),
    'own 300.00>250.00 cut 50.00 add 0.00 | 500.00>0.00 moved 500.00 to [] adv 500.00 | 250.00 250.00 0.00 PAID | IN 250.00 POS sale (edited) | owed -500.00');
  PERFORM pg_temp.eqt('k audit clean', (SELECT count(*)::text FROM public.audit_sale_ledger(t)), '0');
  ok := ok || 'k: own 300 > total 250: till row 300 -> 250 (50 back, own_reduced 50, as a bill without receipts), receipt 500 all to advance'::text;


  -- r15 (Tester run 3): own money 0, receipt 200 on a 500 bill, typed 400 -> till 200 + receipt 200 in
  -- the same edit (the sales trigger did not re-spread: the written paid did not change)
  PERFORM public.process_sale(p_id => k || 'Q', p_shop_id => k || 'C10', p_items => '[]'::jsonb, p_total_amount => 500,
    p_payment_method => 'CASH', p_payment_status => 'UNPAID', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 0);
  PERFORM public.settle_client_payment(p_id => k || 'PQ', p_tenant_id => t, p_client_id => k || 'C10', p_amount => 200,
    p_date => '2026-12-11', p_method => 'CASH', p_notes => NULL, p_recorded_by => u::text, p_bills => ARRAY[k || 'Q']);
  r := pg_temp.ed(k || 'Q', 500, 400, 'CASH', k || 'C10', u, t);
  PERFORM pg_temp.eqt('r15', pg_temp.own(r) || ' | ' || pg_temp.st(k || 'Q') || ' | owed ' || pg_temp.owed(k || 'C10')
      || ' | ' || (SELECT replace(allocated_to::text, k, '') FROM public.client_payments WHERE id = k || 'PQ'),
    'own 0.00>200.00 cut 0.00 add 200.00 | 500.00 400.00 200.00 PARTIAL | IN 200.00 POS sale (edited) | owed 100.00 | [{"amount": 200.00, "sale_id": "Q"}]');
  ok := ok || 'r15: 500 bill, receipt 200, own 0, typed 400 -> till 200 + receipt 200 = 400 in one edit; repeat changes nothing'::text;

  -- r15 FIFO: the receipt was spread by age (no bill named), two open bills; typed paid on the older one
  PERFORM public.process_sale(p_id => k || 'F1', p_shop_id => k || 'C11', p_items => '[]'::jsonb, p_total_amount => 300,
    p_payment_method => 'CASH', p_payment_status => 'UNPAID', p_date => '2026-12-09', p_user_id => u, p_tenant_id => t, p_paid_amount => 0);
  PERFORM public.process_sale(p_id => k || 'F2', p_shop_id => k || 'C11', p_items => '[]'::jsonb, p_total_amount => 300,
    p_payment_method => 'CASH', p_payment_status => 'UNPAID', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 0);
  PERFORM public.settle_client_payment(p_id => k || 'PF1', p_tenant_id => t, p_client_id => k || 'C11', p_amount => 400,
    p_date => '2026-12-11', p_method => 'CASH', p_notes => NULL, p_recorded_by => u::text);
  PERFORM pg_temp.eqt('r15 fifo before', pg_temp.st(k || 'F1') || ' / ' || pg_temp.st(k || 'F2'),
    '300.00 300.00 300.00 PAID | - / 300.00 100.00 100.00 PARTIAL | -');
  r := pg_temp.ed(k || 'F2', 300, 250, 'CASH', k || 'C11', u, t);
  PERFORM pg_temp.eqt('r15 fifo', pg_temp.own(r) || ' | ' || pg_temp.st(k || 'F1') || ' / ' || pg_temp.st(k || 'F2') || ' | owed ' || pg_temp.owed(k || 'C11'),
    'own 0.00>150.00 cut 0.00 add 150.00 | 300.00 300.00 300.00 PAID | - / 300.00 250.00 100.00 PARTIAL | IN 150.00 POS sale (edited) | owed 50.00');
  ok := ok || 'r15 fifo: receipt 400 by age over 300+300 (F2 holds 100), F2 typed 250 -> till 150 + receipt 100; repeat changes nothing'::text;

  -- r09: total lowered to 350, typed 300; the client's advance refits into the gap: answer says receipt_filled 50
  PERFORM public.process_sale(p_id => k || 'N9', p_shop_id => k || 'C12', p_items => '[]'::jsonb, p_total_amount => 500,
    p_payment_method => 'CASH', p_payment_status => 'PARTIAL', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 100);
  PERFORM public.settle_client_payment(p_id => k || 'P9', p_tenant_id => t, p_client_id => k || 'C12', p_amount => 600,
    p_date => '2026-12-11', p_method => 'CASH', p_notes => NULL, p_recorded_by => u::text, p_bills => ARRAY[k || 'N9']);
  PERFORM pg_temp.eqt('r09 before', pg_temp.st(k || 'N9') || ' | owed ' || pg_temp.owed(k || 'C12'),
    '500.00 500.00 400.00 PAID | IN 100.00 POS sale | owed -200.00');
  r := pg_temp.ed(k || 'N9', 350, 300, 'CASH', k || 'C12', u, t);
  PERFORM pg_temp.eqt('r09', pg_temp.own(r) || ' filled ' || (r->>'receipt_filled') || ' | ' || pg_temp.st(k || 'N9') || ' | owed ' || pg_temp.owed(k || 'C12'),
    'own 100.00>0.00 cut 100.00 add 0.00 filled 50.00 | 350.00 350.00 350.00 PAID | - | owed -250.00');
  ok := ok || 'r09: 500 (100 till + 400 receipt, 200 advance) -> 350 typed 300: the advance fills the gap, so the till gives way fully (100 back), bill 350 all receipt; receipt_filled 50; a repeat changes nothing'::text;

  RAISE EXCEPTION 'ALL OK (rolled back): %', array_to_string(ok, E'\n  ');
END
$t$;
