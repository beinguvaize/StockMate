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
--   h..r15  a paid typed on a bill holding receipt money (closed form):
--      X = later collections + the receipt money that reaches the bill
--      (refitted to the new total); typed below X refused; below the total
--      till = P - X; at the total the till stays as far as it fits.
--   p3 the total raised, Received untouched, the till kept; the repeat mark
--   qa a date change moves the receipt to another bill (Tester run 6): the
--      till stays 100, no phantom cash; Received untouched / none / typed
--   qb the total raised with an advance waiting: the till stays 100
--   qc after a mark: the receipt deleted, then real cash typed is recorded;
--      a malformed mark is no mark
--   qp a bill of till money only, an advance arriving on it with the edit
--   qs only the bill's newest edit can be a repeat (Tester run 7): a figure
--      typed again after another save is real, also after a save as CREDIT or
--      with no Received; after 24 hours too
--   qr the race fixture's pattern: date and total flipped back and forth
--   t  tables: the Tester's F2 bill, r07, r09, i, i4, j, k at blank / total /
--      total - 0.01 / total - 1 / lower; every edit sent twice.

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
-- say nothing moved (sent three times). The first answer is returned.
CREATE OR REPLACE FUNCTION pg_temp.ed(p_id text, p_total numeric, p_paid numeric, p_method text, p_shop text,
                                      p_user uuid, p_tenant uuid,
                                      p_date text DEFAULT '2026-12-10') RETURNS jsonb
LANGUAGE plpgsql AS $$
DECLARE r jsonb; r2 jsonb; f1 text; f2 text;
BEGIN
  r := public.edit_sale(p_id => p_id, p_items => '[]'::jsonb, p_total_amount => p_total, p_payment_method => p_method,
    p_payment_status => CASE WHEN p_paid IS NULL THEN 'UNPAID' ELSE 'PAID' END, p_paid_amount => p_paid,
    p_date => p_date, p_shop_id => p_shop, p_user_id => p_user, p_tenant_id => p_tenant);
  f1 := pg_temp.fp(p_tenant);
  r2 := public.edit_sale(p_id => p_id, p_items => '[]'::jsonb, p_total_amount => p_total, p_payment_method => p_method,
    p_payment_status => CASE WHEN p_paid IS NULL THEN 'UNPAID' ELSE 'PAID' END, p_paid_amount => p_paid,
    p_date => p_date, p_shop_id => p_shop, p_user_id => p_user, p_tenant_id => p_tenant);
  f2 := pg_temp.fp(p_tenant);
  IF f1 IS DISTINCT FROM f2 THEN
    RAISE EXCEPTION 'FAIL not idempotent (% total % paid %): after 1st % | after 2nd %', p_id, p_total, p_paid, f1, f2;
  END IF;
  -- a third send (the queue and a retry both resend): same answer, no change
  r2 := public.edit_sale(p_id => p_id, p_items => '[]'::jsonb, p_total_amount => p_total, p_payment_method => p_method,
    p_payment_status => CASE WHEN p_paid IS NULL THEN 'UNPAID' ELSE 'PAID' END, p_paid_amount => p_paid,
    p_date => p_date, p_shop_id => p_shop, p_user_id => p_user, p_tenant_id => p_tenant);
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

-- A client of its own and a bill: `total`, `till` at the counter, a receipt
-- of `rcpt` naming the bill (what the bill cannot hold is the advance),
-- `later` collected later.
CREATE OR REPLACE FUNCTION pg_temp.mk(p_id text, p_total numeric, p_till numeric, p_rcpt numeric, p_later numeric,
                                      p_user uuid, p_tenant uuid) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO public.clients (id, tenant_id, name) VALUES (p_id || 'c', p_tenant, 'client ' || p_id);
  PERFORM public.process_sale(p_id => p_id, p_shop_id => p_id || 'c', p_items => '[]'::jsonb, p_total_amount => p_total,
    p_payment_method => 'CASH', p_payment_status => CASE WHEN p_till > 0 THEN 'PARTIAL' ELSE 'UNPAID' END,
    p_date => '2026-12-10', p_user_id => p_user, p_tenant_id => p_tenant, p_paid_amount => p_till);
  PERFORM public.settle_client_payment(p_id => p_id || 'p', p_tenant_id => p_tenant, p_client_id => p_id || 'c',
    p_amount => p_rcpt, p_date => '2026-12-11', p_method => 'CASH', p_notes => NULL, p_recorded_by => p_user::text,
    p_bills => ARRAY[p_id]);
  IF p_later > 0 THEN
    UPDATE public.sales SET "paidAmount" = "paidAmount" + p_later WHERE id = p_id;
  END IF;
END $$;

-- One table row: the edit sent twice (pg_temp.ed), then the bill's paid,
-- its till row, later collections, receipt money, status and the client's
-- balance; or the refusal.
CREATE OR REPLACE FUNCTION pg_temp.row(p_id text, p_total numeric, p_paid numeric, p_user uuid, p_tenant uuid)
RETURNS text LANGUAGE plpgsql AS $$
DECLARE v text;
BEGIN
  v := pg_temp.try_ed(p_id, p_total, p_paid, 'CASH', p_id || 'c', p_user, p_tenant);
  IF v <> 'ok' THEN
    RETURN 'REFUSED ' || split_part(v, '|', 2) || ': ' || split_part(v, '|', 3);
  END IF;
  RETURN format('paid %s = till %s + later %s + receipt %s, %s | owed %s',
    (SELECT "paidAmount"::numeric(12,2) FROM public.sales WHERE id = p_id),
    (SELECT COALESCE(SUM(amount), 0)::numeric(12,2) FROM public.account_transactions
      WHERE ref_type = 'SALE' AND ref_id = p_id AND note LIKE 'POS sale%'),
    (SELECT COALESCE(SUM(CASE WHEN note = 'Collection reversed' THEN -amount ELSE amount END), 0)::numeric(12,2)
       FROM public.account_transactions WHERE ref_type = 'SALE' AND ref_id = p_id
        AND note IN ('Collection on sale', 'Collection reversed')),
    (SELECT COALESCE(receipt_paid, 0)::numeric(12,2) FROM public.sales WHERE id = p_id),
    (SELECT "paymentStatus" FROM public.sales WHERE id = p_id),
    pg_temp.owed(p_id || 'c'));
END $$;

-- A table row checked against what it must say; returns the row for the list.
CREATE OR REPLACE FUNCTION pg_temp.chk(p_label text, p_got text, p_want text) RETURNS text
LANGUAGE plpgsql AS $$
BEGIN
  PERFORM pg_temp.eqt(p_label, p_got, p_want);
  RETURN p_label || p_got;
END $$;

-- Till rows, receipt money and paid of a bill, another bill's paid, and the
-- shop's cash: cash book in minus out for the named bills, plus receipts.
CREATE OR REPLACE FUNCTION pg_temp.q(p_id text, p_other text, p_client text) RETURNS text
LANGUAGE sql AS $$
  SELECT format('%s paid %s = till %s + receipt %s, %s | other %s | owed %s | cash %s', "totalAmount"::numeric(12,2), "paidAmount"::numeric(12,2),
    (SELECT COALESCE(SUM(CASE direction WHEN 'IN' THEN amount ELSE -amount END), 0)::numeric(12,2)
       FROM public.account_transactions WHERE ref_type = 'SALE' AND ref_id = p_id),
    COALESCE(receipt_paid, 0)::numeric(12,2), "paymentStatus",
    COALESCE((SELECT "paidAmount"::numeric(12,2)::text FROM public.sales WHERE id = p_other), '-'),
    pg_temp.owed(p_client),
    (SELECT COALESCE(SUM(CASE direction WHEN 'IN' THEN amount ELSE -amount END), 0)::numeric(12,2) FROM public.account_transactions
      WHERE ref_id IN (p_id, p_other) OR ref_id IN (SELECT id FROM public.client_payments WHERE client_id = p_client)))
    FROM public.sales WHERE id = p_id
$$;

-- 1000 cash bill dated 12-01 (`till` at the counter), credit 500 dated 12-09,
-- a 300 receipt by age: it sits on the cash bill.
CREATE OR REPLACE FUNCTION pg_temp.mkq(p_id text, p_till numeric, p_user uuid, p_tenant uuid) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO public.clients (id, tenant_id, name) VALUES (p_id || 'c', p_tenant, 'client ' || p_id);
  PERFORM public.process_sale(p_id => p_id || 'o', p_shop_id => p_id || 'c', p_items => '[]'::jsonb, p_total_amount => 500,
    p_payment_method => 'CREDIT', p_payment_status => 'UNPAID', p_date => '2026-12-09', p_user_id => p_user, p_tenant_id => p_tenant, p_paid_amount => 0);
  PERFORM public.process_sale(p_id => p_id, p_shop_id => p_id || 'c', p_items => '[]'::jsonb, p_total_amount => 1000,
    p_payment_method => 'CASH', p_payment_status => CASE WHEN p_till > 0 THEN 'PARTIAL' ELSE 'UNPAID' END, p_date => '2026-12-01',
    p_user_id => p_user, p_tenant_id => p_tenant, p_paid_amount => p_till);
  PERFORM public.settle_client_payment(p_id => p_id || 'p', p_tenant_id => p_tenant, p_client_id => p_id || 'c', p_amount => 300,
    p_date => '2026-12-12', p_method => 'CASH', p_notes => NULL, p_recorded_by => p_user::text);
END $$;

-- 500 = 100 till + 400 receipt, and 200 of advance from a second receipt.
CREATE OR REPLACE FUNCTION pg_temp.mkb(p_id text, p_user uuid, p_tenant uuid) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  PERFORM pg_temp.mk(p_id, 500, 100, 400, 0, p_user, p_tenant);
  PERFORM public.settle_client_payment(p_id => p_id || 'p2', p_tenant_id => p_tenant, p_client_id => p_id || 'c', p_amount => 200,
    p_date => '2026-12-12', p_method => 'CASH', p_notes => NULL, p_recorded_by => p_user::text);
END $$;

DO $t$
DECLARE
  tag text := substr(md5(gen_random_uuid()::text), 1, 6);
  t uuid := gen_random_uuid(); u uuid := gen_random_uuid(); k text; ok text[] := '{}'; r jsonb;
  -- a bill of `total`, `till` at the counter, a receipt of `rcpt` on it, `later` collected later
  rup text; q record; n int := 0;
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
  -- i3: no paid sent (blank, status PARTIAL): the old paid; own money stays
  r := pg_temp.ed(k || 'I', 1000, NULL, 'CASH', k || 'C7', u, t);
  PERFORM pg_temp.eqt('i3 blank', pg_temp.own(r) || ' | ' || pg_temp.st(k || 'I'),
    'own 400.00>400.00 cut 0.00 add 0.00 | 1000.00 900.00 500.00 PARTIAL | IN 400.00 POS sale (edited)');
  -- i4: typed below the receipt money: refused, nothing changes
  PERFORM pg_temp.eqt('i4 below receipt', pg_temp.try_ed(k || 'I', 1000, 200, 'CASH', k || 'C7', u, t) || ' | ' || pg_temp.st(k || 'I'),
    'P0001|PAID_BELOW_COLLECTED|PAID_BELOW_COLLECTED: Client receipts and collections already pay ' || chr(8377) || '500.00 on this bill; Received cannot be below '
    || chr(8377) || '500.00. | 1000.00 900.00 500.00 PARTIAL | IN 400.00 POS sale (edited)');
  ok := ok || 'i: part paid 800 (300 till + 500 receipt): typed 600 -> till 100; typed 900 -> till 400; blank keeps; typed 200 refused (receipts pay 500)'::text;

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
  PERFORM pg_temp.eqt('j3 below receipts + collection', pg_temp.try_ed(k || 'J', 1000, 550, 'CASH', k || 'C8', u, t),
    'P0001|PAID_BELOW_COLLECTED|PAID_BELOW_COLLECTED: Client receipts and collections already pay ' || chr(8377) || '600.00 on this bill; Received cannot be below '
    || chr(8377) || '600.00.');
  r := pg_temp.ed(k || 'J', 1000, 600, 'CASH', k || 'C8', u, t);
  PERFORM pg_temp.eqt('j4 till to 0, collection stays', pg_temp.own(r) || ' | ' || pg_temp.st(k || 'J'),
    'own 150.00>100.00 cut 50.00 add 0.00 | 1000.00 600.00 500.00 PARTIAL | IN 100.00 Collection on sale');
  ok := ok || 'j: 200 till + 100 later + 500 receipt: typed 650 -> till 50, collection stays; typed 50 refused (below the 100 collected); typed 550 refused (receipts + collection pay 600); typed 600 -> till 0'::text;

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

  -- t: tables. Each accepted row on a fresh bill (mk); refused rows change nothing, so
  -- they share one bill. Every edit is sent twice with the whole-shop fingerprint check.
  -- F2 (Tester): 500 = 100 till + 400 receipt, no advance; total lowered to 350.
  PERFORM pg_temp.mk(k || 'T2a', 500, 100, 400, 0, u, t);
  PERFORM pg_temp.mk(k || 'T2b', 500, 100, 400, 0, u, t);
  PERFORM pg_temp.mk(k || 'T2r', 500, 100, 400, 0, u, t);
  ok := ok || pg_temp.chk('F2 blank  : ', pg_temp.row(k || 'T2a', 350, NULL, u, t), 'paid 350.00 = till 100.00 + later 0.00 + receipt 250.00, PAID | owed -150.00')
           || pg_temp.chk('F2 350    : ', pg_temp.row(k || 'T2b', 350, 350, u, t), 'paid 350.00 = till 100.00 + later 0.00 + receipt 250.00, PAID | owed -150.00')
           || pg_temp.chk('F2 349.99 : ', pg_temp.row(k || 'T2r', 350, 349.99, u, t), 'REFUSED PAID_BELOW_COLLECTED: PAID_BELOW_COLLECTED: Client receipts and collections already pay ' || chr(8377) || '350.00 on this bill; Received cannot be below ' || chr(8377) || '350.00.')
           || pg_temp.chk('F2 349    : ', pg_temp.row(k || 'T2r', 350, 349, u, t), 'REFUSED PAID_BELOW_COLLECTED: PAID_BELOW_COLLECTED: Client receipts and collections already pay ' || chr(8377) || '350.00 on this bill; Received cannot be below ' || chr(8377) || '350.00.')
           || pg_temp.chk('F2 300    : ', pg_temp.row(k || 'T2r', 350, 300, u, t), 'REFUSED PAID_BELOW_COLLECTED: PAID_BELOW_COLLECTED: Client receipts and collections already pay ' || chr(8377) || '350.00 on this bill; Received cannot be below ' || chr(8377) || '350.00.')
           || pg_temp.chk('F2 100    : ', pg_temp.row(k || 'T2r', 350, 100, u, t), 'REFUSED PAID_BELOW_COLLECTED: PAID_BELOW_COLLECTED: Client receipts and collections already pay ' || chr(8377) || '350.00 on this bill; Received cannot be below ' || chr(8377) || '350.00.')
           || pg_temp.chk('F2 0      : ', pg_temp.row(k || 'T2r', 350, 0, u, t), 'REFUSED PAID_BELOW_COLLECTED: PAID_BELOW_COLLECTED: Client receipts and collections already pay ' || chr(8377) || '350.00 on this bill; Received cannot be below ' || chr(8377) || '350.00.');
  -- r09: the same bill with a 600 receipt (200 advance); total 350.
  PERFORM pg_temp.mk(k || 'T9a', 500, 100, 600, 0, u, t);
  PERFORM pg_temp.mk(k || 'T9b', 500, 100, 600, 0, u, t);
  PERFORM pg_temp.mk(k || 'T9r', 500, 100, 600, 0, u, t);
  ok := ok || pg_temp.chk('r09 blank : ', pg_temp.row(k || 'T9a', 350, NULL, u, t), 'paid 350.00 = till 100.00 + later 0.00 + receipt 250.00, PAID | owed -350.00')
           || pg_temp.chk('r09 350   : ', pg_temp.row(k || 'T9b', 350, 350, u, t), 'paid 350.00 = till 100.00 + later 0.00 + receipt 250.00, PAID | owed -350.00')
           || pg_temp.chk('r09 349.99: ', pg_temp.row(k || 'T9r', 350, 349.99, u, t), 'REFUSED PAID_BELOW_COLLECTED: PAID_BELOW_COLLECTED: Client receipts and collections already pay ' || chr(8377) || '350.00 on this bill; Received cannot be below ' || chr(8377) || '350.00.')
           || pg_temp.chk('r09 349   : ', pg_temp.row(k || 'T9r', 350, 349, u, t), 'REFUSED PAID_BELOW_COLLECTED: PAID_BELOW_COLLECTED: Client receipts and collections already pay ' || chr(8377) || '350.00 on this bill; Received cannot be below ' || chr(8377) || '350.00.')
           || pg_temp.chk('r09 300   : ', pg_temp.row(k || 'T9r', 350, 300, u, t), 'REFUSED PAID_BELOW_COLLECTED: PAID_BELOW_COLLECTED: Client receipts and collections already pay ' || chr(8377) || '350.00 on this bill; Received cannot be below ' || chr(8377) || '350.00.');
  -- r07: 800 = 200 till + 100 later + 500 receipt; total stays 800.
  PERFORM pg_temp.mk(k || 'T7a', 800, 200, 500, 100, u, t);
  PERFORM pg_temp.mk(k || 'T7b', 800, 200, 500, 100, u, t);
  PERFORM pg_temp.mk(k || 'T7c', 800, 200, 500, 100, u, t);
  PERFORM pg_temp.mk(k || 'T7d', 800, 200, 500, 100, u, t);
  PERFORM pg_temp.mk(k || 'T7r', 800, 200, 500, 100, u, t);
  ok := ok || pg_temp.chk('r07 blank : ', pg_temp.row(k || 'T7a', 800, NULL, u, t), 'paid 800.00 = till 200.00 + later 100.00 + receipt 500.00, PAID | owed 0.00')
           || pg_temp.chk('r07 799.99: ', pg_temp.row(k || 'T7b', 800, 799.99, u, t), 'paid 799.99 = till 199.99 + later 100.00 + receipt 500.00, PARTIAL | owed 0.01')
           || pg_temp.chk('r07 799   : ', pg_temp.row(k || 'T7c', 800, 799, u, t), 'paid 799.00 = till 199.00 + later 100.00 + receipt 500.00, PARTIAL | owed 1.00')
           || pg_temp.chk('r07 600   : ', pg_temp.row(k || 'T7d', 800, 600, u, t), 'paid 600.00 = till 0.00 + later 100.00 + receipt 500.00, PARTIAL | owed 200.00')
           || pg_temp.chk('r07 599.99: ', pg_temp.row(k || 'T7r', 800, 599.99, u, t), 'REFUSED PAID_BELOW_COLLECTED: PAID_BELOW_COLLECTED: Client receipts and collections already pay ' || chr(8377) || '600.00 on this bill; Received cannot be below ' || chr(8377) || '600.00.')
           || pg_temp.chk('r07 400   : ', pg_temp.row(k || 'T7r', 800, 400, u, t), 'REFUSED PAID_BELOW_COLLECTED: PAID_BELOW_COLLECTED: Client receipts and collections already pay ' || chr(8377) || '600.00 on this bill; Received cannot be below ' || chr(8377) || '600.00.')
           || pg_temp.chk('r07 50    : ', pg_temp.row(k || 'T7r', 800, 50, u, t), 'REFUSED PAID_BELOW_COLLECTED: PAID_BELOW_COLLECTED: This bill has ' || chr(8377) || '100.00 collected later; paid cannot go below that.');
  -- i: 1000 = 300 till + 500 receipt (part paid 800).
  PERFORM pg_temp.mk(k || 'TIa', 1000, 300, 500, 0, u, t);
  PERFORM pg_temp.mk(k || 'TIb', 1000, 300, 500, 0, u, t);
  PERFORM pg_temp.mk(k || 'TIc', 1000, 300, 500, 0, u, t);
  PERFORM pg_temp.mk(k || 'TId', 1000, 300, 500, 0, u, t);
  PERFORM pg_temp.mk(k || 'TIr', 1000, 300, 500, 0, u, t);
  ok := ok || pg_temp.chk('i blank   : ', pg_temp.row(k || 'TIa', 1000, NULL, u, t), 'paid 800.00 = till 300.00 + later 0.00 + receipt 500.00, PARTIAL | owed 200.00')
           || pg_temp.chk('i 1000    : ', pg_temp.row(k || 'TIb', 1000, 1000, u, t), 'paid 1000.00 = till 500.00 + later 0.00 + receipt 500.00, PAID | owed 0.00')
           || pg_temp.chk('i 999.99  : ', pg_temp.row(k || 'TIc', 1000, 999.99, u, t), 'paid 999.99 = till 499.99 + later 0.00 + receipt 500.00, PARTIAL | owed 0.01')
           || pg_temp.chk('i 999     : ', pg_temp.row(k || 'TId', 1000, 999, u, t), 'paid 999.00 = till 499.00 + later 0.00 + receipt 500.00, PARTIAL | owed 1.00')
           || pg_temp.chk('i 499.99  : ', pg_temp.row(k || 'TIr', 1000, 499.99, u, t), 'REFUSED PAID_BELOW_COLLECTED: PAID_BELOW_COLLECTED: Client receipts and collections already pay ' || chr(8377) || '500.00 on this bill; Received cannot be below ' || chr(8377) || '500.00.')
           || pg_temp.chk('i 200     : ', pg_temp.row(k || 'TIr', 1000, 200, u, t), 'REFUSED PAID_BELOW_COLLECTED: PAID_BELOW_COLLECTED: Client receipts and collections already pay ' || chr(8377) || '500.00 on this bill; Received cannot be below ' || chr(8377) || '500.00.');
  -- i4: the same bill, total lowered to 600 (receipt 500 fits).
  PERFORM pg_temp.mk(k || 'T4a', 1000, 300, 500, 0, u, t);
  PERFORM pg_temp.mk(k || 'T4b', 1000, 300, 500, 0, u, t);
  PERFORM pg_temp.mk(k || 'T4c', 1000, 300, 500, 0, u, t);
  PERFORM pg_temp.mk(k || 'T4r', 1000, 300, 500, 0, u, t);
  ok := ok || pg_temp.chk('i4 T600 blank : ', pg_temp.row(k || 'T4a', 600, NULL, u, t), 'paid 600.00 = till 300.00 + later 0.00 + receipt 300.00, PAID | owed -200.00')
           || pg_temp.chk('i4 T600 599.99: ', pg_temp.row(k || 'T4b', 600, 599.99, u, t), 'paid 599.99 = till 99.99 + later 0.00 + receipt 500.00, PARTIAL | owed 0.01')
           || pg_temp.chk('i4 T600 599   : ', pg_temp.row(k || 'T4c', 600, 599, u, t), 'paid 599.00 = till 99.00 + later 0.00 + receipt 500.00, PARTIAL | owed 1.00')
           || pg_temp.chk('i4 T600 499.99: ', pg_temp.row(k || 'T4r', 600, 499.99, u, t), 'REFUSED PAID_BELOW_COLLECTED: PAID_BELOW_COLLECTED: Client receipts and collections already pay ' || chr(8377) || '500.00 on this bill; Received cannot be below ' || chr(8377) || '500.00.');
  -- j: 1000 = 200 till + 100 later + 500 receipt.
  PERFORM pg_temp.mk(k || 'TJa', 1000, 200, 500, 100, u, t);
  PERFORM pg_temp.mk(k || 'TJb', 1000, 200, 500, 100, u, t);
  PERFORM pg_temp.mk(k || 'TJc', 1000, 200, 500, 100, u, t);
  PERFORM pg_temp.mk(k || 'TJr', 1000, 200, 500, 100, u, t);
  ok := ok || pg_temp.chk('j blank   : ', pg_temp.row(k || 'TJa', 1000, NULL, u, t), 'paid 800.00 = till 200.00 + later 100.00 + receipt 500.00, PARTIAL | owed 200.00')
           || pg_temp.chk('j 999.99  : ', pg_temp.row(k || 'TJb', 1000, 999.99, u, t), 'paid 999.99 = till 399.99 + later 100.00 + receipt 500.00, PARTIAL | owed 0.01')
           || pg_temp.chk('j 600     : ', pg_temp.row(k || 'TJc', 1000, 600, u, t), 'paid 600.00 = till 0.00 + later 100.00 + receipt 500.00, PARTIAL | owed 400.00')
           || pg_temp.chk('j 599.99  : ', pg_temp.row(k || 'TJr', 1000, 599.99, u, t), 'REFUSED PAID_BELOW_COLLECTED: PAID_BELOW_COLLECTED: Client receipts and collections already pay ' || chr(8377) || '600.00 on this bill; Received cannot be below ' || chr(8377) || '600.00.')
           || pg_temp.chk('j 50      : ', pg_temp.row(k || 'TJr', 1000, 50, u, t), 'REFUSED PAID_BELOW_COLLECTED: PAID_BELOW_COLLECTED: This bill has ' || chr(8377) || '100.00 collected later; paid cannot go below that.');
  -- k: 800 = 300 till + 500 receipt; total lowered to 250 (own above the total).
  PERFORM pg_temp.mk(k || 'TKa', 800, 300, 500, 0, u, t);
  PERFORM pg_temp.mk(k || 'TKb', 800, 300, 500, 0, u, t);
  PERFORM pg_temp.mk(k || 'TKr', 800, 300, 500, 0, u, t);
  ok := ok || pg_temp.chk('k T250 blank : ', pg_temp.row(k || 'TKa', 250, NULL, u, t), 'paid 250.00 = till 250.00 + later 0.00 + receipt 0.00, PAID | owed -500.00')
           || pg_temp.chk('k T250 250   : ', pg_temp.row(k || 'TKb', 250, 250, u, t), 'paid 250.00 = till 250.00 + later 0.00 + receipt 0.00, PAID | owed -500.00')
           || pg_temp.chk('k T250 249.99: ', pg_temp.row(k || 'TKr', 250, 249.99, u, t), 'REFUSED PAID_BELOW_COLLECTED: PAID_BELOW_COLLECTED: Client receipts and collections already pay ' || chr(8377) || '250.00 on this bill; Received cannot be below ' || chr(8377) || '250.00.')
           || pg_temp.chk('k T250 249   : ', pg_temp.row(k || 'TKr', 250, 249, u, t), 'REFUSED PAID_BELOW_COLLECTED: PAID_BELOW_COLLECTED: Client receipts and collections already pay ' || chr(8377) || '250.00 on this bill; Received cannot be below ' || chr(8377) || '250.00.');
  -- unchanged edit of a full bill with an advance (no till cut for receipts):
  -- 500 = 100 till + 400 receipt, receipt 600 (200 advance), total 500, paid sent back 500.
  PERFORM pg_temp.mk(k || 'TUa', 500, 100, 600, 0, u, t);
  ok := ok || pg_temp.chk('u same 500: ', pg_temp.row(k || 'TUa', 500, 500, u, t), 'paid 500.00 = till 100.00 + later 0.00 + receipt 400.00, PAID | owed -200.00');
  -- p3: 1000 = 300 till + 700 receipt (receipt 2000, 1300 advance); the total
  -- raised to 1500 with Received left at 1000: the till stays 300, receipts
  -- fill 1200.
  PERFORM pg_temp.mk(k || 'T3p', 1000, 300, 2000, 0, u, t);
  -- Sent three times with 1000 (the form's figure, as the queue or a retry
  -- resends it): the first save raises the paid to 1500 and marks it; the
  -- resends find the mark and change nothing; 1000 typed again on purpose
  -- cannot be told from a resend. Then a deliberate 1200: refused at 1500;
  -- Received 1500 (what the form shows after the save): no change, and it is
  -- now the newest edit, so 1000 after it is a real figure: refused.
  ok := ok || pg_temp.chk('p3 1000 x3  : ', pg_temp.row(k || 'T3p', 1500, 1000, u, t), 'paid 1500.00 = till 300.00 + later 0.00 + receipt 1200.00, PAID | owed -800.00')
           || pg_temp.chk('p3 1000 again: ', pg_temp.row(k || 'T3p', 1500, 1000, u, t), 'paid 1500.00 = till 300.00 + later 0.00 + receipt 1200.00, PAID | owed -800.00');
  PERFORM pg_temp.eqt('p3 one mark', (SELECT count(*)::text FROM public.audit_log WHERE entity_id = k || 'T3p' AND action = 'SALE_EDIT_PAID_RAISED'), '1');
  ok := ok || pg_temp.chk('p3 1200     : ', pg_temp.row(k || 'T3p', 1500, 1200, u, t), 'REFUSED PAID_BELOW_COLLECTED: PAID_BELOW_COLLECTED: Client receipts and collections already pay ' || chr(8377) || '1500.00 on this bill; Received cannot be below ' || chr(8377) || '1500.00.');
  -- the same edit arriving late, after the receipt dropped to 1000 (the
  -- replay left paid 1300 = till 300 + receipt 1000): still that edit
  -- again; the paid stays as it is now, nothing moves (no till cut). A new
  -- figure, 1200, is a real edit: X is now 1000, so the till gives 100 back.
  UPDATE public.client_payments SET amount = 1000 WHERE id = k || 'T3pp';
  PERFORM public._fifo_replay_client_payments(t, k || 'T3pc');
  ok := ok || pg_temp.chk('p3 late 1000: ', pg_temp.row(k || 'T3p', 1500, 1000, u, t), 'paid 1300.00 = till 300.00 + later 0.00 + receipt 1000.00, PARTIAL | owed 200.00')
           || pg_temp.chk('p3 late 1200: ', pg_temp.row(k || 'T3p', 1500, 1200, u, t), 'paid 1200.00 = till 200.00 + later 0.00 + receipt 1000.00, PARTIAL | owed 300.00');
  PERFORM pg_temp.mk(k || 'T4p', 1000, 300, 2000, 0, u, t);
  PERFORM pg_temp.row(k || 'T4p', 1500, 1000, u, t);
  ok := ok || pg_temp.chk('p4 1500 x3  : ', pg_temp.row(k || 'T4p', 1500, 1500, u, t), 'paid 1500.00 = till 300.00 + later 0.00 + receipt 1200.00, PAID | owed -800.00')
           || pg_temp.chk('p4 1000 after it: ', pg_temp.row(k || 'T4p', 1500, 1000, u, t), 'REFUSED PAID_BELOW_COLLECTED: PAID_BELOW_COLLECTED: Client receipts and collections already pay ' || chr(8377) || '1500.00 on this bill; Received cannot be below ' || chr(8377) || '1500.00.');
  PERFORM pg_temp.eqt('p4 two marks', (SELECT count(*)::text FROM public.audit_log WHERE entity_id = k || 'T4p' AND action = 'SALE_EDIT_PAID_RAISED'), '2');

  -- qa: the date moved past the credit bill: the 300 receipt goes to it, by age.
  FOR q IN SELECT * FROM (VALUES
      (1000, 400::numeric, '1000.00 paid 100.00 = till 100.00 + receipt 0.00, PARTIAL | other 300.00 | owed 1100.00 | cash 400.00'),
      (1000, NULL,         '1000.00 paid 100.00 = till 100.00 + receipt 0.00, PARTIAL | other 300.00 | owed 1100.00 | cash 400.00'),
      (900,  400,          '900.00 paid 100.00 = till 100.00 + receipt 0.00, PARTIAL | other 300.00 | owed 1000.00 | cash 400.00'),
      (900,  NULL,         '900.00 paid 100.00 = till 100.00 + receipt 0.00, PARTIAL | other 300.00 | owed 1000.00 | cash 400.00'),
      (1100, 400,          '1100.00 paid 100.00 = till 100.00 + receipt 0.00, PARTIAL | other 300.00 | owed 1200.00 | cash 400.00'),
      (1000, 500,          '1000.00 paid 500.00 = till 500.00 + receipt 0.00, PARTIAL | other 300.00 | owed 700.00 | cash 800.00')) v(tot, paid, want)
  LOOP
    n := n + 1; rup := k || 'QA' || n;
    PERFORM pg_temp.mkq(rup, 100, u, t);
    PERFORM pg_temp.eqt('qa start', pg_temp.q(rup, rup || 'o', rup || 'c'),
      '1000.00 paid 400.00 = till 100.00 + receipt 300.00, PARTIAL | other 0.00 | owed 1100.00 | cash 400.00');
    PERFORM pg_temp.ed(rup, q.tot, q.paid, 'CASH', rup || 'c', u, t, '2026-12-10');
    ok := ok || pg_temp.chk(format('qa date, T%s P%s : ', q.tot, COALESCE(q.paid::text, 'none')), pg_temp.q(rup, rup || 'o', rup || 'c'), q.want);
  END LOOP;
  -- on the first one (paid 100, mark 400 -> 100) 50 is collected later: the
  -- bill is no longer as the mark left it, so 400 typed is a real figure
  UPDATE public.sales SET "paidAmount" = "paidAmount" + 50 WHERE id = k || 'QA1';
  PERFORM pg_temp.ed(k || 'QA1', 1000, 400, 'CASH', k || 'QA1c', u, t, '2026-12-10');
  ok := ok || pg_temp.chk('qa then 50 collected, 400 typed : ', pg_temp.q(k || 'QA1', k || 'QA1o', k || 'QA1c'),
    '1000.00 paid 400.00 = till 400.00 + receipt 0.00, PARTIAL | other 300.00 | owed 800.00 | cash 700.00');

  -- qb: 500 = 100 till + 400 receipt, advance 200, the total raised.
  n := 0;
  FOR q IN SELECT * FROM (VALUES
      (800, 500::numeric, '800.00 paid 700.00 = till 100.00 + receipt 600.00, PARTIAL | other - | owed 100.00 | cash 700.00'),
      (800, NULL,         '800.00 paid 700.00 = till 100.00 + receipt 600.00, PARTIAL | other - | owed 100.00 | cash 700.00'),
      (800, 700,          '800.00 paid 700.00 = till 100.00 + receipt 600.00, PARTIAL | other - | owed 100.00 | cash 700.00'),
      (800, 750,          '800.00 paid 750.00 = till 150.00 + receipt 600.00, PARTIAL | other - | owed 50.00 | cash 750.00'),
      (800, 800,          '800.00 paid 800.00 = till 200.00 + receipt 600.00, PAID | other - | owed 0.00 | cash 800.00'),
      (700, 500,          '700.00 paid 700.00 = till 100.00 + receipt 600.00, PAID | other - | owed 0.00 | cash 700.00'),
      (701, NULL,         '701.00 paid 700.00 = till 100.00 + receipt 600.00, PARTIAL | other - | owed 1.00 | cash 700.00'),
      (600, 500,          '600.00 paid 600.00 = till 100.00 + receipt 500.00, PAID | other - | owed -100.00 | cash 700.00'),
      (900, 500,          '900.00 paid 700.00 = till 100.00 + receipt 600.00, PARTIAL | other - | owed 200.00 | cash 700.00')) v(tot, paid, want)
  LOOP
    n := n + 1; rup := k || 'QB' || n;
    PERFORM pg_temp.mkb(rup, u, t);
    PERFORM pg_temp.ed(rup, q.tot, q.paid, 'CASH', rup || 'c', u, t);
    ok := ok || pg_temp.chk(format('qb raise T%s P%s : ', q.tot, COALESCE(q.paid::text, 'none')), pg_temp.q(rup, NULL, rup || 'c'), q.want);
  END LOOP;

  -- qc: on the first (paid 700, mark 500 -> 700) the 400 receipt is deleted;
  -- the bill shows 300. Received 500 typed: 200 taken now, it is recorded.
  PERFORM public.delete_client_payment(t, k || 'QB1p');
  ok := ok || pg_temp.chk('qc receipt deleted : ', pg_temp.q(k || 'QB1', NULL, k || 'QB1c'),
    '800.00 paid 300.00 = till 100.00 + receipt 200.00, PARTIAL | other - | owed 500.00 | cash 300.00');
  PERFORM pg_temp.ed(k || 'QB1', 800, 500, 'CASH', k || 'QB1c', u, t);
  ok := ok || pg_temp.chk('qc 500 typed      : ', pg_temp.q(k || 'QB1', NULL, k || 'QB1c'),
    '800.00 paid 500.00 = till 300.00 + receipt 200.00, PARTIAL | other - | owed 300.00 | cash 500.00');
  -- malformed marks, newer than the good one: ignored, no cast error; the
  -- good mark still answers the repeat.
  PERFORM pg_temp.mkb(k || 'QC', u, t);
  PERFORM pg_temp.ed(k || 'QC', 800, 500, 'CASH', k || 'QCc', u, t);
  INSERT INTO public.audit_log (tenant_id, action, entity_type, entity_id, summary, metadata, created_at)
  SELECT t, 'SALE_EDIT_PAID_RAISED', 'sale', k || 'QC', 'malformed', m, now() + interval '1 hour'
    FROM unnest(ARRAY['{"typed": "abc", "total": 800}', '{"typed": {}, "total": null}', '[]', '7']::jsonb[]) m;
  r := pg_temp.ed(k || 'QC', 800, 500, 'CASH', k || 'QCc', u, t);
  ok := ok || pg_temp.chk('qc malformed marks : ', 'same_edit ' || (r->>'same_edit') || ' ' || pg_temp.q(k || 'QC', NULL, k || 'QCc'),
    'same_edit true 800.00 paid 700.00 = till 100.00 + receipt 600.00, PARTIAL | other - | owed 100.00 | cash 700.00');
  UPDATE public.audit_log SET deleted_at = now() WHERE entity_id = k || 'QC' AND action = 'SALE_EDIT_PAID_RAISED' AND jsonb_typeof(metadata->'typed') = 'number';
  ok := ok || pg_temp.chk('qc only malformed  : ', split_part(pg_temp.try_ed(k || 'QC', 800, 500, 'CASH', k || 'QCc', u, t), '|', 2), 'PAID_BELOW_COLLECTED');

  -- qp: 500 all till money, an advance of 200, the total raised to 800: the
  -- advance comes onto the bill with the save, no till money moves.
  FOR q IN SELECT * FROM (VALUES
      ('QP1', 500::numeric, '800.00 paid 700.00 = till 500.00 + receipt 200.00, PARTIAL | other - | owed 100.00 | cash 700.00'),
      ('QP2', NULL,         '800.00 paid 700.00 = till 500.00 + receipt 200.00, PARTIAL | other - | owed 100.00 | cash 700.00'),
      ('QP3', 600,          '800.00 paid 800.00 = till 600.00 + receipt 200.00, PAID | other - | owed 0.00 | cash 800.00'),
      ('QP4', 800,          '800.00 paid 800.00 = till 800.00 + receipt 0.00, PAID | other - | owed -200.00 | cash 1000.00')) v(id, paid, want)
  LOOP
    PERFORM pg_temp.mk(k || q.id, 500, 500, 200, 0, u, t);
    PERFORM pg_temp.ed(k || q.id, 800, q.paid, 'CASH', k || q.id || 'c', u, t);
    ok := ok || pg_temp.chk(format('qp till-only T800 P%s : ', COALESCE(q.paid::text, 'none')), pg_temp.q(k || q.id, NULL, k || q.id || 'c'), q.want);
    PERFORM pg_temp.eqt('qp invoice', (SELECT paid_amount::numeric(12,2)::text FROM public.invoices WHERE id = 'INV-' || k || q.id),
      (SELECT "paidAmount"::numeric(12,2)::text FROM public.sales WHERE id = k || q.id));
  END LOOP;

  -- qs: only the newest edit can be a repeat. Every edit is sent three times.
  -- 500 till, a 200 advance; the total to 800 with 500 left: 700.
  FOR q IN SELECT * FROM (VALUES
      ('QS1', '500 then 600 then 500', ARRAY[500, 600, 500, 600, 500]::numeric[], ARRAY['700.00 till 500.00', '600.00 till 400.00', '500.00 till 300.00', '600.00 till 400.00', '500.00 till 300.00']),
      ('QS2', '500 then 499.99',       ARRAY[500, 499.99, 500]::numeric[],        ARRAY['700.00 till 500.00', '499.99 till 299.99', '500.00 till 300.00']),
      ('QS3', '500 then none then 500', ARRAY[500, NULL, 500]::numeric[],         ARRAY['700.00 till 500.00', '700.00 till 500.00', '500.00 till 300.00']),
      ('QS4', '500 then 700 (the form) then 500', ARRAY[500, 700, 500]::numeric[], ARRAY['700.00 till 500.00', '700.00 till 500.00', '500.00 till 300.00'])) v(id, what, sends, want)
  LOOP
    PERFORM pg_temp.mk(k || q.id, 500, 500, 200, 0, u, t);
    FOR n IN 1..cardinality(q.sends) LOOP
      PERFORM pg_temp.ed(k || q.id, 800, q.sends[n], 'CASH', k || q.id || 'c', u, t);
      PERFORM pg_temp.eqt(format('qs %s step %s', q.what, n), (SELECT format('%s till %s', "paidAmount"::numeric(12,2),
        (SELECT SUM(amount)::numeric(12,2) FROM public.account_transactions WHERE ref_type = 'SALE' AND ref_id = s.id)) FROM public.sales s WHERE id = k || q.id), q.want[n]);
    END LOOP;
    PERFORM pg_temp.eqt('qs marks ' || q.what, (SELECT count(*)::text FROM public.audit_log WHERE entity_id = k || q.id AND action = 'SALE_EDIT_PAID_RAISED'), cardinality(q.sends)::text);
    ok := ok || format('qs %s: paid %s', q.what, array_to_string(q.want, ', '));
  END LOOP;
  -- the date moved, the receipt left (400 -> 100); 450 saved, corrected to 400
  PERFORM pg_temp.mkq(k || 'QS5', 100, u, t);
  PERFORM pg_temp.ed(k || 'QS5', 1000, 400, 'CASH', k || 'QS5c', u, t);
  PERFORM pg_temp.ed(k || 'QS5', 1000, 450, 'CASH', k || 'QS5c', u, t);
  PERFORM pg_temp.ed(k || 'QS5', 1000, 400, 'CASH', k || 'QS5c', u, t);
  ok := ok || pg_temp.chk('qs date change, 450, then 400 : ', pg_temp.q(k || 'QS5', k || 'QS5o', k || 'QS5c'),
    '1000.00 paid 400.00 = till 400.00 + receipt 0.00, PARTIAL | other 300.00 | owed 800.00 | cash 700.00');
  -- a save as CREDIT in between: 300 of real cash afterwards is recorded
  PERFORM pg_temp.mkq(k || 'QS6', 0, u, t);
  PERFORM pg_temp.ed(k || 'QS6', 1000, 300, 'CASH', k || 'QS6c', u, t);
  PERFORM pg_temp.eqt('qs credit start', pg_temp.q(k || 'QS6', k || 'QS6o', k || 'QS6c'),
    '1000.00 paid 0.00 = till 0.00 + receipt 0.00, UNPAID | other 300.00 | owed 1200.00 | cash 300.00');
  PERFORM pg_temp.ed(k || 'QS6', 1000, 0, 'CREDIT', k || 'QS6c', u, t);
  PERFORM pg_temp.eqt('qs credit marked', (SELECT string_agg(metadata->>'method', ',' ORDER BY created_at) FROM public.audit_log WHERE entity_id = k || 'QS6' AND action = 'SALE_EDIT_PAID_RAISED'), 'CASH,CREDIT');
  PERFORM pg_temp.ed(k || 'QS6', 1000, 300, 'CASH', k || 'QS6c', u, t);
  ok := ok || pg_temp.chk('qs CREDIT in between, then 300 cash : ', pg_temp.q(k || 'QS6', k || 'QS6o', k || 'QS6c'),
    '1000.00 paid 300.00 = till 300.00 + receipt 0.00, PARTIAL | other 300.00 | owed 900.00 | cash 600.00');
  -- 24 hours: at 23 hours a repeat, at 25 a real figure
  PERFORM pg_temp.mk(k || 'QS7', 500, 500, 200, 0, u, t);
  PERFORM pg_temp.ed(k || 'QS7', 800, 500, 'CASH', k || 'QS7c', u, t);
  UPDATE public.audit_log SET created_at = now() - interval '23 hours' WHERE entity_id = k || 'QS7' AND action = 'SALE_EDIT_PAID_RAISED';
  r := pg_temp.ed(k || 'QS7', 800, 500, 'CASH', k || 'QS7c', u, t);
  ok := ok || pg_temp.chk('qs 500 again at 23 hours : ', 'same_edit ' || (r->>'same_edit') || ' ' || pg_temp.q(k || 'QS7', NULL, k || 'QS7c'),
    'same_edit true 800.00 paid 700.00 = till 500.00 + receipt 200.00, PARTIAL | other - | owed 100.00 | cash 700.00');
  UPDATE public.audit_log SET created_at = now() - interval '25 hours' WHERE entity_id = k || 'QS7' AND action = 'SALE_EDIT_PAID_RAISED';
  r := pg_temp.ed(k || 'QS7', 800, 500, 'CASH', k || 'QS7c', u, t);
  ok := ok || pg_temp.chk('qs 500 again at 25 hours : ', 'same_edit ' || (r->>'same_edit') || ' ' || pg_temp.q(k || 'QS7', NULL, k || 'QS7c'),
    'same_edit false 800.00 paid 500.00 = till 300.00 + receipt 200.00, PARTIAL | other - | owed 300.00 | cash 500.00');
  -- a walk-in bill given a client who has an advance: the advance comes onto
  -- it; sent again, the till stays; the invoice says the same paid
  INSERT INTO public.clients (id, tenant_id, name) VALUES (k || 'QS9c', t, 'client QS9');
  PERFORM public.settle_client_payment(p_id => k || 'QS9p', p_tenant_id => t, p_client_id => k || 'QS9c', p_amount => 200,
    p_date => '2026-12-11', p_method => 'CASH', p_notes => NULL, p_recorded_by => u::text, p_bills => NULL);
  PERFORM public.process_sale(p_id => k || 'QS9', p_shop_id => NULL, p_items => '[]'::jsonb, p_total_amount => 800, p_payment_method => 'CASH',
    p_payment_status => 'PARTIAL', p_date => '2026-12-10', p_user_id => u, p_tenant_id => t, p_paid_amount => 500);
  PERFORM pg_temp.ed(k || 'QS9', 800, 500, 'CASH', k || 'QS9c', u, t);
  ok := ok || pg_temp.chk('qs walk-in given a client with an advance : ', pg_temp.q(k || 'QS9', NULL, k || 'QS9c')
      || ' | invoice ' || (SELECT paid_amount::numeric(12,2) FROM public.invoices WHERE id = 'INV-' || k || 'QS9'),
    '800.00 paid 700.00 = till 500.00 + receipt 200.00, PARTIAL | other - | owed 100.00 | cash 700.00 | invoice 700.00');
  -- a bill whose paid always equals what was typed gets no mark
  PERFORM pg_temp.mk(k || 'QS8', 1000, 300, 200, 0, u, t);
  PERFORM pg_temp.ed(k || 'QS8', 1000, 600, 'CASH', k || 'QS8c', u, t);
  PERFORM pg_temp.eqt('qs no mark', (SELECT count(*)::text FROM public.audit_log WHERE entity_id = k || 'QS8' AND action = 'SALE_EDIT_PAID_RAISED'), '0');

  -- qr: total 900 / date 12-01 and total 1000 / date 12-10 in turn, eight
  -- edits, Received none or as the form shows it: the till never moves.
  FOR q IN SELECT * FROM (VALUES ('QR1', 0, false), ('QR2', 0, true), ('QR3', 100, false), ('QR4', 100, true)) v(id, till, form)
  LOOP
    PERFORM pg_temp.mkq(k || q.id, q.till, u, t);
    FOR n IN 1..8 LOOP
      PERFORM pg_temp.ed(k || q.id, CASE WHEN n % 2 = 1 THEN 1000 ELSE 900 END,
        CASE WHEN q.form THEN (SELECT "paidAmount" FROM public.sales WHERE id = k || q.id) END, 'CASH', k || q.id || 'c', u, t,
        CASE WHEN n % 2 = 1 THEN '2026-12-10' ELSE '2026-12-01' END);
      PERFORM pg_temp.eqt(format('qr %s edit %s', q.id, n), pg_temp.q(k || q.id, k || q.id || 'o', k || q.id || 'c'),
        CASE WHEN n % 2 = 1
          THEN format('1000.00 paid %s = till %s + receipt 0.00, %s | other 300.00 | owed %s | cash %s', q.till::numeric(12,2), q.till::numeric(12,2),
                 CASE WHEN q.till > 0 THEN 'PARTIAL' ELSE 'UNPAID' END, (1200 - q.till)::numeric(12,2), (300 + q.till)::numeric(12,2))
          ELSE format('900.00 paid %s = till %s + receipt 300.00, PARTIAL | other 0.00 | owed %s | cash %s', (300 + q.till)::numeric(12,2),
                 q.till::numeric(12,2), (1100 - q.till)::numeric(12,2), (300 + q.till)::numeric(12,2)) END);
    END LOOP;
    ok := ok || format('qr till %s, Received %s: 8 flips of date and total, sent 3 times each: till and cash never move', q.till, CASE WHEN q.form THEN 'untouched' ELSE 'none' END);
  END LOOP;

  PERFORM pg_temp.eqt('t audit clean', (SELECT count(*)::text FROM public.audit_sale_ledger(t)), '0');

  RAISE EXCEPTION 'ALL OK (rolled back): %', array_to_string(ok, E'\n  ');
END
$t$;
