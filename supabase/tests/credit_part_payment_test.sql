-- ==============================================================
-- Money paid on a credit bill is a client payment (20270101)
-- ==============================================================
-- Exercises 20270101_credit_part_payment_is_a_payment.sql through the real
-- functions and triggers. Side-effect-free: everything runs inside one DO
-- block that ends in RAISE EXCEPTION, so it always rolls back. A pass ends
-- with 'ALL OK' and the figures in the exception text; a failed check raises
-- 'FAIL ...' instead.
--
-- Builds its own throwaway shop (tenant, owner login, Cash account, one client
-- per case, fresh ids per run), so it never touches a real shop. Run on DEV.
-- It also adds two counting triggers (sales, clients) inside the transaction
-- to prove the replay does not re-enter itself; they roll back with the rest.
--
--   a  credit sale, nothing paid
--   b  credit sale part paid at the counter, then a later client payment:
--      the part payment survives
--   c  credit bill tendered beyond its total, excess through
--      settle_client_payment: total credited = total tendered
--   d  advance first, then a credit sale smaller than and one larger than it;
--      plus the recursion proof (each replay re-sums the client once)
--   e  settle_sale_payment on a credit bill (money lands on the oldest bill),
--      then a later client payment
--   f  the same process_sale sent twice; the same settle_sale_payment twice
--   g  void a part-paid credit sale; delete a client payment; edit one
--   h  cash sale part paid + settle_sale_payment on it: the old path; a walk-in
--      credit sale with a paid part is left as it was
--   i  credit limit still sees what the bill adds
--   j  restore guard: with app.restoring on, nothing re-derives
--   k  one payment over six bills: each bill written once
--   l  edit / delete a receipt after its bill was voided (real functions):
--      the voided bill keeps VOIDED and takes no money
--   m  edit_sale on a part-paid credit bill: new total, then a new client
--   n  unvoid_sale on a part-paid credit bill: no free money
--   o  sales return against a part-paid credit bill, then its reversal
--
-- GL: each payment row posts one account_transactions row (PAYMENT) and one
-- PAYMENT journal Dr 1000 / Cr 1100; the replay's shuffling posts no cash-book
-- row and does not re-post the sale journal.

CREATE OR REPLACE FUNCTION pg_temp.eq(p_label text, p_got numeric, p_want numeric) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  IF p_got IS DISTINCT FROM p_want THEN
    RAISE EXCEPTION 'FAIL %: got % want %', p_label, p_got, p_want;
  END IF;
END $$;

CREATE OR REPLACE FUNCTION pg_temp.eqt(p_label text, p_got text, p_want text) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  IF p_got IS DISTINCT FROM p_want THEN
    RAISE EXCEPTION 'FAIL %: got % want %', p_label, p_got, p_want;
  END IF;
END $$;

CREATE OR REPLACE FUNCTION pg_temp.bill(p_sale text, p_paid numeric, p_status text) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE r record;
BEGIN
  SELECT "paidAmount" AS paid, "paymentStatus" AS st INTO r FROM public.sales WHERE id = p_sale;
  IF r.paid IS DISTINCT FROM p_paid OR r.st IS DISTINCT FROM p_status THEN
    RAISE EXCEPTION 'FAIL bill %: got % %, want % %', p_sale, r.paid, r.st, p_paid, p_status;
  END IF;
END $$;

-- client: outstanding, live payments pool, live payment rows, cash-book total
-- and rows for its payments, PAYMENT journals, cash-book rows on its credit bills
CREATE OR REPLACE FUNCTION pg_temp.client(p_client text, p_owes numeric, p_pool numeric, p_rows int, p_cash numeric)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE v_owes numeric; v_pool numeric; v_rows int; v_cash numeric; v_ncash int; v_gl int; v_glbad int; v_salecash int;
BEGIN
  SELECT outstanding_balance INTO v_owes FROM public.clients WHERE id = p_client;
  SELECT COALESCE(sum(amount), 0), count(*) INTO v_pool, v_rows
    FROM public.client_payments WHERE client_id = p_client AND deleted_at IS NULL;
  SELECT COALESCE(sum(a.amount), 0), count(*) INTO v_cash, v_ncash
    FROM public.account_transactions a
    JOIN public.client_payments p ON p.id = a.ref_id AND p.tenant_id = a.tenant_id
   WHERE a.ref_type = 'PAYMENT' AND p.client_id = p_client;
  SELECT count(*) INTO v_gl FROM public.gl_journals g
    JOIN public.client_payments p ON p.id = g.reference_id AND p.tenant_id = g.tenant_id
   WHERE g.reference_type = 'PAYMENT' AND p.client_id = p_client;
  -- every PAYMENT journal is exactly Dr 1000 = amount, Cr 1100 = amount
  SELECT count(*) INTO v_glbad FROM public.gl_journals g
    JOIN public.client_payments p ON p.id = g.reference_id AND p.tenant_id = g.tenant_id
   WHERE g.reference_type = 'PAYMENT' AND p.client_id = p_client
     AND NOT EXISTS (
           SELECT 1 FROM (
             SELECT count(*) AS nl,
                    COALESCE(sum(l.debit)  FILTER (WHERE ga.code = '1000'), 0) AS dr_cash,
                    COALESCE(sum(l.credit) FILTER (WHERE ga.code = '1100'), 0) AS cr_ar
               FROM public.gl_lines l JOIN public.gl_accounts ga ON ga.id = l.account_id
              WHERE l.journal_id = g.id) x
            WHERE x.nl = 2 AND x.dr_cash = p.amount AND x.cr_ar = p.amount);
  SELECT count(*) INTO v_salecash FROM public.account_transactions a
    JOIN public.sales s ON s.id = a.ref_id AND s.tenant_id = a.tenant_id
   WHERE a.ref_type = 'SALE' AND s."shopId" = p_client AND s."paymentMethod" = 'CREDIT';
  IF v_owes IS DISTINCT FROM p_owes OR v_pool <> p_pool OR v_rows <> p_rows
     OR v_cash <> p_cash OR v_ncash <> p_rows OR v_gl <> p_rows OR v_glbad <> 0 OR v_salecash <> 0 THEN
    RAISE EXCEPTION 'FAIL client %: owes % pool % rows % cash % (% rows) gl % (bad %) credit-bill cash rows %; want owes % pool % rows % cash %',
      p_client, v_owes, v_pool, v_rows, v_cash, v_ncash, v_gl, v_glbad, v_salecash, p_owes, p_pool, p_rows, p_cash;
  END IF;
END $$;

CREATE OR REPLACE FUNCTION pg_temp.sell(p_id text, p_client text, p_total numeric, p_method text, p_paid numeric, p_date text)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM public.process_sale(
    p_id             => p_id,
    p_shop_id        => p_client,
    p_items          => '[]'::jsonb,
    p_total_amount   => p_total,
    p_payment_method => p_method,
    p_payment_status => CASE WHEN p_method = 'CREDIT' THEN 'UNPAID' ELSE 'PAID' END,
    p_date           => p_date,
    p_user_id        => current_setting('pp_test.user')::uuid,
    p_tenant_id      => current_setting('pp_test.tenant')::uuid,
    p_paid_amount    => p_paid);
END $$;

CREATE OR REPLACE FUNCTION pg_temp.collect(p_id text, p_client text, p_amount numeric, p_date date, p_method text DEFAULT 'CASH')
RETURNS jsonb LANGUAGE plpgsql AS $$
BEGIN
  RETURN public.settle_client_payment(p_id, current_setting('pp_test.tenant')::uuid, p_client, p_amount, p_date, p_method, NULL, NULL);
END $$;

CREATE OR REPLACE FUNCTION pg_temp.pp_count() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO pg_temp._pp_events (tbl, op, row_id, depth, flag)
  VALUES (TG_TABLE_NAME, TG_OP, NEW.id, pg_trigger_depth(), COALESCE(current_setting('app.fifo_replay', true), ''));
  RETURN NULL;
END $$;

CREATE TEMP TABLE IF NOT EXISTS _pp_events (n serial, tbl text, op text, row_id text, depth int, flag text);

DO $t$
DECLARE
  tag  text := substr(md5(gen_random_uuid()::text), 1, 6);
  t    uuid := gen_random_uuid();
  u    uuid := gen_random_uuid();
  k    text;           -- id prefix for this run
  cA text; cB text; cC text; cD text; cE text; cF text; cG text; cH text; cI text; cJ text; cK text;
  cL text; cM text; cM2 text; cN text; cO text;
  r    jsonb;
  j1   uuid; j2 uuid;
  n    int; n2 int;
  v    numeric;
  ok   text[] := ARRAY[]::text[];
BEGIN
  k := 'PPT' || tag || '-';
  PERFORM set_config('pp_test.tenant', t::text, true);
  PERFORM set_config('pp_test.user', u::text, true);
  INSERT INTO public.tenants (id, name, slug) VALUES (t, 'Part payment test ' || tag, 'pp-test-' || tag);
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (u::text, 'pp test owner', t, ARRAY['OWNER']);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', u, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', u::text, true);
  INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance, is_default)
  VALUES (k || 'CASH', t, 'Cash', 'CASH', 0, true);
  cA := k || 'CA'; cB := k || 'CB'; cC := k || 'CC'; cD := k || 'CD'; cE := k || 'CE'; cF := k || 'CF';
  cG := k || 'CG'; cH := k || 'CH'; cI := k || 'CI'; cJ := k || 'CJ'; cK := k || 'CK';
  cL := k || 'CL'; cM := k || 'CM'; cM2 := k || 'CM2'; cN := k || 'CN'; cO := k || 'CO';
  INSERT INTO public.clients (id, tenant_id, name, credit_limit)
  SELECT x, t, 'pp client ' || right(x, 2), CASE WHEN x = cI THEN 500 ELSE 0 END
    FROM unnest(ARRAY[cA, cB, cC, cD, cE, cF, cG, cH, cI, cJ, cK, cL, cM, cM2, cN, cO]) AS x;

  CREATE TRIGGER zz_pp_count_sales AFTER INSERT OR UPDATE ON public.sales
    FOR EACH ROW EXECUTE FUNCTION pg_temp.pp_count();
  CREATE TRIGGER zz_pp_count_clients AFTER UPDATE ON public.clients
    FOR EACH ROW EXECUTE FUNCTION pg_temp.pp_count();

  -- a. credit sale, nothing paid
  PERFORM pg_temp.sell(k || 'A1', cA, 100, 'CREDIT', NULL, '2026-11-01');
  PERFORM pg_temp.bill(k || 'A1', 0, 'UNPAID');
  PERFORM pg_temp.client(cA, 100, 0, 0, 0);
  ok := ok || 'a: credit 100 unpaid, owes 100, no payment, no cash'::text;

  -- b. part paid at the counter, then a later payment: the part survives
  PERFORM pg_temp.sell(k || 'B1', cB, 200, 'CREDIT', 50, '2026-11-01');
  PERFORM pg_temp.bill(k || 'B1', 50, 'PARTIAL');
  PERFORM pg_temp.eqt('b CP row method', (SELECT payment_method || ' ' || amount::text || ' ' || date FROM public.client_payments WHERE id = 'CP-' || k || 'B1'), 'CASH 50.00 2026-11-01');
  PERFORM pg_temp.eq('b invoice paid', (SELECT paid_amount FROM public.invoices WHERE id = 'INV-' || k || 'B1'), 50);
  PERFORM pg_temp.client(cB, 150, 50, 1, 50);
  SELECT id INTO j1 FROM public.gl_journals WHERE reference_type = 'SALE' AND reference_id = k || 'B1';
  r := pg_temp.collect(k || 'PB2', cB, 30, DATE '2026-11-05');
  PERFORM pg_temp.bill(k || 'B1', 80, 'PARTIAL');
  PERFORM pg_temp.client(cB, 120, 80, 2, 80);
  SELECT id INTO j2 FROM public.gl_journals WHERE reference_type = 'SALE' AND reference_id = k || 'B1';
  IF j1 IS NULL OR j1 IS DISTINCT FROM j2 THEN RAISE EXCEPTION 'FAIL b: the replay re-posted the sale journal (% -> %)', j1, j2; END IF;
  ok := ok || 'b: 200 part paid 50 -> 50 PARTIAL owes 150; +30 later -> 80 PARTIAL owes 120, cash 80 in 2 rows, sale journal untouched'::text;

  -- c. the proven case: 53.10 bill, 8000 tendered, excess via settle_client_payment
  PERFORM pg_temp.sell(k || 'C1', cC, 53.10, 'CREDIT', 8000, '2026-11-02');
  r := pg_temp.collect(k || 'PC2', cC, 7946.90, DATE '2026-11-02');
  PERFORM pg_temp.bill(k || 'C1', 53.10, 'PAID');
  PERFORM pg_temp.client(cC, -7946.90, 8000, 2, 8000);
  ok := ok || 'c: 53.10 bill, 8000 tendered -> bill PAID, pool 8000, owes -7946.90, cash 8000'::text;

  -- d. advance first, then a smaller and a larger credit sale; recursion proof
  r := pg_temp.collect(k || 'PD0', cD, 500, DATE '2026-11-01');
  PERFORM pg_temp.client(cD, -500, 500, 1, 500);
  DELETE FROM pg_temp._pp_events;
  PERFORM pg_temp.sell(k || 'D1', cD, 300, 'CREDIT', NULL, '2026-11-02');
  PERFORM pg_temp.bill(k || 'D1', 300, 'PAID');
  PERFORM pg_temp.eqt('d invoice D1', (SELECT payment_status || ' ' || paid_amount::text FROM public.invoices WHERE id = 'INV-' || k || 'D1'), 'PAID 300.00');
  PERFORM pg_temp.client(cD, -200, 500, 1, 500);
  -- the replay's own write on D1 happens with the flag on, and only once
  SELECT count(*) INTO n FROM pg_temp._pp_events WHERE tbl = 'sales' AND op = 'UPDATE' AND row_id = k || 'D1' AND flag = 'on';
  PERFORM pg_temp.eq('d D1 replay writes', n, 1);
  SELECT max(depth) INTO n FROM pg_temp._pp_events;
  PERFORM pg_temp.eq('d max trigger depth', n, 2);
  -- each replay / recalc re-sums the client once: insert-trigger replay, the
  -- totalCogs update's recalc, process_sale's closing replay = 3. A replay
  -- re-entered from its own sales write would add a 4th.
  SELECT count(*) INTO n FROM pg_temp._pp_events WHERE tbl = 'clients' AND row_id = cD;
  PERFORM pg_temp.eq('d client re-sums for one sale', n, 3);
  PERFORM pg_temp.sell(k || 'D2', cD, 400, 'CREDIT', NULL, '2026-11-03');
  PERFORM pg_temp.bill(k || 'D1', 300, 'PAID');
  PERFORM pg_temp.bill(k || 'D2', 200, 'PARTIAL');
  PERFORM pg_temp.client(cD, 200, 500, 1, 500);
  ok := ok || 'd: advance 500 -> sale 300 PAID at once (owes -200) -> sale 400 gets 200 PARTIAL (owes 200); replay wrote D1 once at depth 2, 3 client re-sums'::text;

  -- e. settle_sale_payment on a credit bill, then a later payment
  PERFORM pg_temp.sell(k || 'E1', cE, 100, 'CREDIT', NULL, '2026-11-01');
  PERFORM pg_temp.sell(k || 'E2', cE, 100, 'CREDIT', NULL, '2026-11-02');
  r := public.settle_sale_payment(k || 'E2', 60, t, 'UPI', DATE '2026-11-04');
  PERFORM pg_temp.eqt('e return', format('%s %s %s %s %s', r->>'paid_amount', r->>'outstanding', r->>'status', r->>'recorded', r->>'method'), '0.00 100.00 UNPAID 60.00 UPI');
  PERFORM pg_temp.bill(k || 'E1', 60, 'PARTIAL');
  PERFORM pg_temp.bill(k || 'E2', 0, 'UNPAID');
  PERFORM pg_temp.eqt('e payment row', (SELECT payment_method || ' ' || amount::text FROM public.client_payments WHERE id = r->>'payment_id'), 'UPI 60.00');
  PERFORM pg_temp.client(cE, 140, 60, 1, 60);
  r := pg_temp.collect(k || 'PE3', cE, 50, DATE '2026-11-06');
  PERFORM pg_temp.bill(k || 'E1', 100, 'PAID');
  PERFORM pg_temp.bill(k || 'E2', 10, 'PARTIAL');
  PERFORM pg_temp.client(cE, 90, 110, 2, 110);
  ok := ok || 'e: Record payment 60 UPI on the newer bill -> lands on the older (60 PARTIAL), return paid 0 / outstanding 100 / recorded 60; +50 later -> 100 PAID + 10 PARTIAL, owes 90'::text;

  -- f. the same calls sent twice
  PERFORM pg_temp.sell(k || 'B1', cB, 200, 'CREDIT', 50, '2026-11-01');
  PERFORM pg_temp.bill(k || 'B1', 80, 'PARTIAL');
  PERFORM pg_temp.client(cB, 120, 80, 2, 80);
  PERFORM pg_temp.sell(k || 'F1', cF, 100, 'CREDIT', NULL, '2026-11-01');
  r := public.settle_sale_payment(k || 'F1', 40, t, 'CASH', DATE '2026-11-02');
  r := public.settle_sale_payment(k || 'F1', 40, t, 'CASH', DATE '2026-11-02');
  PERFORM pg_temp.bill(k || 'F1', 80, 'PARTIAL');
  PERFORM pg_temp.client(cF, 20, 80, 2, 80);
  -- a third send once the bill is nearly settled is capped at what it owes
  r := public.settle_sale_payment(k || 'F1', 40, t, 'CASH', DATE '2026-11-02');
  PERFORM pg_temp.eq('f capped', (r->>'recorded')::numeric, 20);
  PERFORM pg_temp.bill(k || 'F1', 100, 'PAID');
  PERFORM pg_temp.client(cF, 0, 100, 3, 100);
  ok := ok || 'f: process_sale resent = no change (B1 80, 2 rows); settle_sale_payment 40 resent = recorded twice (80), a 3rd capped at 20'::text;

  -- g. void a part-paid credit sale; delete a payment; edit a payment
  PERFORM pg_temp.sell(k || 'G1', cG, 100, 'CREDIT', 30, '2026-11-01');
  PERFORM pg_temp.sell(k || 'G2', cG, 50, 'CREDIT', NULL, '2026-11-02');
  PERFORM pg_temp.bill(k || 'G1', 30, 'PARTIAL');
  PERFORM pg_temp.client(cG, 120, 30, 1, 30);
  PERFORM public.void_sale(k || 'G1', 'pp test', u);
  PERFORM pg_temp.bill(k || 'G2', 30, 'PARTIAL');
  PERFORM pg_temp.client(cG, 20, 30, 1, 30);
  IF to_regprocedure('public.delete_client_payment(uuid,text)') IS NOT NULL THEN
    PERFORM public.delete_client_payment(t, 'CP-' || k || 'G1');
  ELSE
    UPDATE public.client_payments SET deleted_at = now() WHERE id = 'CP-' || k || 'G1';
  END IF;
  PERFORM pg_temp.bill(k || 'G2', 0, 'UNPAID');
  PERFORM pg_temp.client(cG, 50, 0, 0, 0);
  IF to_regprocedure('public.edit_client_payment(uuid,text,numeric,text,date,text)') IS NOT NULL THEN
    PERFORM public.edit_client_payment(t, k || 'PB2', 100, NULL, NULL, NULL);
  ELSE
    UPDATE public.client_payments SET amount = 100 WHERE id = k || 'PB2';
  END IF;
  PERFORM pg_temp.bill(k || 'B1', 150, 'PARTIAL');
  PERFORM pg_temp.client(cB, 50, 150, 2, 150);
  ok := ok || 'g: void 100 (30 paid) -> its 30 moves to the 50 bill (owes 20); delete that payment -> 50 UNPAID, cash row + journal gone; edit 30 -> 100 -> B1 150, cash 150'::text;

  -- h. non-credit paths unchanged; walk-in credit with a paid part untouched
  PERFORM pg_temp.sell(k || 'H1', cH, 100, 'CASH', 40, '2026-11-01');
  PERFORM pg_temp.bill(k || 'H1', 40, 'PARTIAL');
  PERFORM pg_temp.eq('h sale cash', (SELECT sum(amount) FROM public.account_transactions WHERE ref_type = 'SALE' AND ref_id = k || 'H1'), 40);
  -- Since 20270132 (collections are receipts) Record payment on a cash bill
  -- of a client is a receipt pinned to that bill, not a second sale cash row.
  r := public.settle_sale_payment(k || 'H1', 60, t, 'CASH', DATE '2026-11-03');
  PERFORM pg_temp.eqt('h return', format('%s %s %s', r->>'paid_amount', r->>'status', r->>'recorded'), '100.00 PAID 60.00');
  PERFORM pg_temp.bill(k || 'H1', 100, 'PAID');
  SELECT sum(amount), count(*) INTO v, n FROM public.account_transactions WHERE ref_type = 'SALE' AND ref_id = k || 'H1';
  PERFORM pg_temp.eq('h sale cash total', v, 40);
  PERFORM pg_temp.eq('h sale cash rows', n, 1);
  PERFORM pg_temp.eq('h one payment row', (SELECT count(*) FROM public.client_payments WHERE client_id = cH), 1);
  PERFORM pg_temp.eq('h owes', (SELECT outstanding_balance FROM public.clients WHERE id = cH), 0);
  PERFORM pg_temp.sell(k || 'W1', NULL, 100, 'CREDIT', 20, '2026-11-01');
  PERFORM pg_temp.bill(k || 'W1', 20, 'PARTIAL');
  PERFORM pg_temp.eq('h walk-in no payment row', (SELECT count(*) FROM public.client_payments WHERE id = 'CP-' || k || 'W1'), 0);
  ok := ok || 'h: cash 100 part paid 40 (cash row 40) + settle 60 -> PAID by a 60 receipt (sale cash row 40 only); walk-in credit 100 paid 20 stays 20 PARTIAL'::text;

  -- i. credit limit (500) sees what each bill adds
  PERFORM pg_temp.sell(k || 'I1', cI, 600, 'CREDIT', 150, '2026-11-01');
  PERFORM pg_temp.client(cI, 450, 150, 1, 150);
  n := 0;
  BEGIN
    PERFORM pg_temp.sell(k || 'I2', cI, 100, 'CREDIT', NULL, '2026-11-02');
  EXCEPTION WHEN check_violation THEN
    IF SQLERRM LIKE 'CREDIT_LIMIT_EXCEEDED%' THEN n := 1; ELSE RAISE; END IF;
  END;
  PERFORM pg_temp.eq('i over limit refused', n, 1);
  PERFORM pg_temp.eq('i refused sale absent', (SELECT count(*) FROM public.sales WHERE id = k || 'I2'), 0);
  PERFORM pg_temp.sell(k || 'I3', cI, 100, 'CREDIT', 60, '2026-11-03');
  PERFORM pg_temp.client(cI, 490, 210, 2, 210);
  ok := ok || 'i: limit 500: 600 paid 150 ok (owes 450); +100 unpaid refused; +100 paid 60 ok (owes 490)'::text;

  -- j. restore guard
  r := pg_temp.collect(k || 'PJ0', cJ, 100, DATE '2026-11-01');
  PERFORM pg_temp.client(cJ, -100, 100, 1, 100);
  PERFORM set_config('app.restoring', 'on', true);
  INSERT INTO public.sales (id, tenant_id, "shopId", items, "totalAmount", "paymentMethod", "paymentStatus", "paidAmount", date)
  VALUES (k || 'J1', t, cJ, '[]'::jsonb, 50, 'CREDIT', 'UNPAID', 0, '2026-11-02');
  INSERT INTO public.client_payments (id, tenant_id, client_id, amount, date, payment_method)
  VALUES (k || 'PJ1', t, cJ, 70, '2026-11-02', 'CASH');
  UPDATE public.sales SET "totalAmount" = 60 WHERE id = k || 'J1';
  PERFORM set_config('app.restoring', '', true);
  PERFORM pg_temp.bill(k || 'J1', 0, 'UNPAID');
  PERFORM pg_temp.eq('j owes unchanged', (SELECT outstanding_balance FROM public.clients WHERE id = cJ), -100);
  PERFORM pg_temp.eq('j no cash row', (SELECT count(*) FROM public.account_transactions WHERE ref_id = k || 'PJ1'), 0);
  ok := ok || 'j: restoring on: credit sale + payment + edit put back as written (J1 0 UNPAID, owes -100, no cash row)'::text;

  -- k. a payment that covers many bills: each bill written once, terminates
  FOR n2 IN 1..6 LOOP
    PERFORM pg_temp.sell(k || 'K' || n2, cK, 10 * n2, 'CREDIT', NULL, '2026-11-0' || n2);
  END LOOP;
  DELETE FROM pg_temp._pp_events;
  r := pg_temp.collect(k || 'PK', cK, 210, DATE '2026-11-09');
  SELECT count(*) INTO n FROM pg_temp._pp_events WHERE tbl = 'sales' AND op = 'UPDATE';
  PERFORM pg_temp.eq('k bill writes', n, 6);
  SELECT count(*) INTO n FROM pg_temp._pp_events WHERE tbl = 'clients' AND row_id = cK;
  PERFORM pg_temp.eq('k client re-sums', n, 1);
  PERFORM pg_temp.client(cK, 0, 210, 1, 210);
  ok := ok || 'k: 6 bills (10..60) settled by one 210 payment: 6 bill writes, 1 re-sum, owes 0'::text;

  -- l. edit / delete a receipt after its bill was voided, through the real
  --    functions: the voided bill keeps VOIDED and takes no money
  PERFORM pg_temp.sell(k || 'V1', cL, 100, 'CREDIT', 30, '2026-11-01');
  PERFORM pg_temp.sell(k || 'V2', cL, 50, 'CREDIT', NULL, '2026-11-02');
  PERFORM public.void_sale(k || 'V1', 'pp test', u);
  PERFORM public.edit_client_payment(t, 'CP-' || k || 'V1', 40, NULL, NULL, NULL);
  PERFORM pg_temp.bill(k || 'V1', 30, 'VOIDED');
  PERFORM pg_temp.bill(k || 'V2', 40, 'PARTIAL');
  PERFORM pg_temp.client(cL, 10, 40, 1, 40);
  PERFORM public.delete_client_payment(t, 'CP-' || k || 'V1');
  PERFORM pg_temp.bill(k || 'V1', 30, 'VOIDED');
  PERFORM pg_temp.bill(k || 'V2', 0, 'UNPAID');
  PERFORM pg_temp.client(cL, 50, 0, 0, 0);
  ok := ok || 'l: void 100 (30 paid), edit receipt 30 -> 40: voided bill stays VOIDED, the 50 bill gets 40 (owes 10); delete -> 50 UNPAID (owes 50)'::text;

  -- m. edit_sale on a part-paid credit bill: change the total, then the client
  PERFORM pg_temp.sell(k || 'L1', cM, 200, 'CREDIT', 50, '2026-11-01');
  PERFORM pg_temp.sell(k || 'L2', cM, 100, 'CREDIT', NULL, '2026-11-02');
  PERFORM public.edit_sale(p_id => k || 'L1', p_items => '[]'::jsonb, p_total_amount => 150, p_payment_method => 'CREDIT',
    p_payment_status => 'PARTIAL', p_paid_amount => 50, p_date => '2026-11-01', p_shop_id => cM, p_user_id => u, p_tenant_id => t);
  PERFORM pg_temp.bill(k || 'L1', 50, 'PARTIAL');
  PERFORM pg_temp.client(cM, 200, 50, 1, 50);
  PERFORM public.edit_sale(p_id => k || 'L1', p_items => '[]'::jsonb, p_total_amount => 150, p_payment_method => 'CREDIT',
    p_payment_status => 'PARTIAL', p_paid_amount => 50, p_date => '2026-11-01', p_shop_id => cM2, p_user_id => u, p_tenant_id => t);
  PERFORM pg_temp.bill(k || 'L1', 0, 'UNPAID');
  PERFORM pg_temp.bill(k || 'L2', 50, 'PARTIAL');
  PERFORM pg_temp.client(cM, 50, 50, 1, 50);
  PERFORM pg_temp.client(cM2, 150, 0, 0, 0);
  ok := ok || 'm: edit_sale 200 (50 paid) -> 150: 50 PARTIAL, owes 200; moved to another client: the 50 stays with the payer (on its 100 bill, owes 50), new client owes 150'::text;

  -- n. unvoid_sale on a part-paid credit bill: no free money
  PERFORM pg_temp.sell(k || 'M1', cN, 100, 'CREDIT', 30, '2026-11-01');
  PERFORM pg_temp.sell(k || 'M2', cN, 50, 'CREDIT', NULL, '2026-11-02');
  PERFORM public.void_sale(k || 'M1', 'pp test', u);
  PERFORM public.unvoid_sale(k || 'M1', NULL, u);
  PERFORM pg_temp.bill(k || 'M1', 30, 'PARTIAL');
  PERFORM pg_temp.bill(k || 'M2', 0, 'UNPAID');
  PERFORM pg_temp.client(cN, 120, 30, 1, 30);
  ok := ok || 'n: void then unvoid 100 (30 paid): back to 30 PARTIAL, not PAID; owes 120'::text;

  -- o. a sales return against a part-paid credit bill, then its reversal.
  --    Right after each call the balance is bills - payments - returns. (A
  --    later re-sum ignores returns: a pre-existing gap, see the migration
  --    report; not asserted here.)
  PERFORM pg_temp.sell(k || 'N1', cO, 100, 'CREDIT', 30, '2026-11-01');
  PERFORM public.process_sales_return(k || 'R1', t, k || 'N1', 'INV-' || k || 'N1', cO, 'pp client', '[]'::jsonb, 40, 'pp test', DATE '2026-11-03');
  PERFORM pg_temp.bill(k || 'N1', 30, 'PARTIAL');
  PERFORM pg_temp.client(cO, 30, 30, 1, 30);
  PERFORM public.reverse_sales_return(k || 'R1', t);
  PERFORM pg_temp.client(cO, 70, 30, 1, 30);
  ok := ok || 'o: 100 (30 paid), return 40 -> owes 30; reversed -> owes 70; the 30 payment untouched'::text;

  RAISE EXCEPTION 'ALL OK (% checks): %', cardinality(ok), array_to_string(ok, ' || ');
END
$t$;
