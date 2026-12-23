-- ==============================================================
-- Every collection is one editable receipt (20270132)
-- ==============================================================
-- Exercises 20270132_collections_are_receipts.sql through the real functions
-- and triggers. Side-effect-free: one DO block that ends in RAISE EXCEPTION,
-- so it always rolls back. A pass ends with 'ALL OK'; a failed check raises
-- 'FAIL ...'. Builds its own throwaway shop (fresh ids per run). Run on DEV.
--
--   a  full pay of an unpaid cash bill: one receipt, bill PAID, no sale cash row
--   b  split over a part-paid cash bill, a credit bill and an unpaid cash bill
--   c  overpay -> advance; a later unpaid cash bill takes the advance at once
--   d  edit the receipt down, then up past the bills (advance)
--   e  edit date and method: one cash-book row and one journal, moved
--   f  delete the receipt: bills back to their own money
--   g  bill voided, then deleted, after the payment: the money moves on
--   h  a sales return on a bill a receipt paid: balance = _client_balance
--   i  the same op id twice: one receipt
--   j  the old call shape (5 named params, defaults) still works
--   k  receipts recorded before 20270132 keep paying credit bills only
--   l  one-bill Record payment (settle_sale_payment) on a cash bill of a
--      client: a receipt pinned to that bill; walk-in bill: old path
--   m  Day Book figures for the collection day (cash book, receipts)
--   n  edit_sale on a bill carrying receipt money: the cash book reposts the
--      bill's own money only
--   o  restore guard
--   z  whole shop: cash book IN = GL Dr Cash = money actually received;
--      audit_sale_ledger clean; every client stored balance = _client_balance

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

-- bill: paid, status, receipt part, cash-book total for the bill (ref SALE)
CREATE OR REPLACE FUNCTION pg_temp.bill(p_sale text, p_paid numeric, p_status text, p_rp numeric, p_salecash numeric)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE r record; v_cash numeric;
BEGIN
  SELECT "paidAmount" AS paid, "paymentStatus" AS st, receipt_paid AS rp INTO r FROM public.sales WHERE id = p_sale;
  SELECT COALESCE(sum(CASE WHEN direction = 'OUT' THEN -amount ELSE amount END), 0) INTO v_cash
    FROM public.account_transactions WHERE ref_type = 'SALE' AND ref_id = p_sale;
  IF r.paid IS DISTINCT FROM p_paid OR r.st IS DISTINCT FROM p_status OR r.rp IS DISTINCT FROM p_rp
     OR v_cash IS DISTINCT FROM p_salecash THEN
    RAISE EXCEPTION 'FAIL bill %: got paid % % receipt % salecash %, want % % % %',
      p_sale, r.paid, r.st, r.rp, v_cash, p_paid, p_status, p_rp, p_salecash;
  END IF;
END $$;

-- client: stored balance (and = _client_balance), live receipts total and
-- count, their cash-book total and rows, PAYMENT journals (each exactly
-- Dr 1000 / Cr 1100 = amount)
CREATE OR REPLACE FUNCTION pg_temp.client(p_client text, p_owes numeric, p_pool numeric, p_rows int)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE v_owes numeric; v_def numeric; v_pool numeric; v_rows int; v_cash numeric; v_ncash int; v_gl int; v_glbad int;
BEGIN
  SELECT outstanding_balance INTO v_owes FROM public.clients WHERE id = p_client;
  v_def := public._client_balance(current_setting('cr_test.tenant')::uuid, p_client);
  SELECT COALESCE(sum(amount), 0), count(*) INTO v_pool, v_rows
    FROM public.client_payments WHERE client_id = p_client AND deleted_at IS NULL;
  SELECT COALESCE(sum(a.amount), 0), count(*) INTO v_cash, v_ncash
    FROM public.account_transactions a
    JOIN public.client_payments p ON p.id = a.ref_id AND p.tenant_id = a.tenant_id
   WHERE a.ref_type = 'PAYMENT' AND p.client_id = p_client;
  SELECT count(*) INTO v_gl FROM public.gl_journals g
    JOIN public.client_payments p ON p.id = g.reference_id AND p.tenant_id = g.tenant_id
   WHERE g.reference_type = 'PAYMENT' AND p.client_id = p_client;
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
  IF v_owes IS DISTINCT FROM p_owes OR v_def IS DISTINCT FROM p_owes OR v_pool <> p_pool OR v_rows <> p_rows
     OR v_cash <> p_pool OR v_ncash <> p_rows OR v_gl <> p_rows OR v_glbad <> 0 THEN
    RAISE EXCEPTION 'FAIL client %: owes % (def %) pool % rows % cash % (% rows) gl % (bad %); want owes % pool % rows %',
      p_client, v_owes, v_def, v_pool, v_rows, v_cash, v_ncash, v_gl, v_glbad, p_owes, p_pool, p_rows;
  END IF;
END $$;

-- the receipt's spread, as "sale:amount,sale:amount" (sale id without the run prefix)
CREATE OR REPLACE FUNCTION pg_temp.spread(p_pay text) RETURNS text
LANGUAGE sql AS $$
  SELECT COALESCE(string_agg(split_part(e->>'sale_id', '-', 2) || ':' || ((e->>'amount')::numeric)::text, ',' ORDER BY o), '')
    FROM public.client_payments p, jsonb_array_elements(p.allocated_to) WITH ORDINALITY AS x(e, o)
   WHERE p.id = p_pay;
$$;

CREATE OR REPLACE FUNCTION pg_temp.sell(p_id text, p_client text, p_total numeric, p_method text, p_paid numeric, p_date text)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM public.process_sale(
    p_id             => p_id,
    p_shop_id        => p_client,
    p_items          => '[]'::jsonb,
    p_total_amount   => p_total,
    p_payment_method => p_method,
    p_payment_status => CASE WHEN p_method = 'CREDIT' THEN 'UNPAID'
                             WHEN COALESCE(p_paid, p_total) >= p_total THEN 'PAID'
                             WHEN COALESCE(p_paid, 0) > 0 THEN 'PARTIAL' ELSE 'UNPAID' END,
    p_date           => p_date,
    p_user_id        => current_setting('cr_test.user')::uuid,
    p_tenant_id      => current_setting('cr_test.tenant')::uuid,
    p_paid_amount    => p_paid);
END $$;

CREATE OR REPLACE FUNCTION pg_temp.collect(p_id text, p_client text, p_amount numeric, p_date date, p_method text DEFAULT 'CASH')
RETURNS jsonb LANGUAGE plpgsql AS $$
BEGIN
  RETURN public.settle_client_payment(p_id, current_setting('cr_test.tenant')::uuid, p_client, p_amount, p_date, p_method, NULL, NULL);
END $$;

DO $t$
DECLARE
  tag  text := substr(md5(gen_random_uuid()::text), 1, 6);
  t    uuid := gen_random_uuid();
  u    uuid := gen_random_uuid();
  k    text;
  cA text; cB text; cC text; cD text; cE text; cF text; cG text; cH text; cI text; cJ text; cK text; cL text; cM text; cN text; cO text;
  r    jsonb;
  n    int;
  v    numeric; v2 numeric;
  ok   text[] := ARRAY[]::text[];
BEGIN
  k := 'CRT' || tag || '-';
  PERFORM set_config('cr_test.tenant', t::text, true);
  PERFORM set_config('cr_test.user', u::text, true);
  INSERT INTO public.tenants (id, name, slug) VALUES (t, 'Collections test ' || tag, 'cr-test-' || tag);
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (u::text, 'cr test owner', t, ARRAY['OWNER']);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', u, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', u::text, true);
  INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance, is_default)
  VALUES (k || 'CASH', t, 'Cash', 'CASH', 0, true), (k || 'UPI', t, 'UPI', 'UPI', 0, false);
  cA := k || 'CA'; cB := k || 'CB'; cC := k || 'CC'; cD := k || 'CD'; cE := k || 'CE'; cF := k || 'CF';
  cG := k || 'CG'; cH := k || 'CH'; cI := k || 'CI'; cJ := k || 'CJ'; cK := k || 'CK'; cL := k || 'CL';
  cM := k || 'CM'; cN := k || 'CN'; cO := k || 'CO';
  INSERT INTO public.clients (id, tenant_id, name, credit_limit)
  SELECT x, t, 'cr client ' || right(x, 2), 0
    FROM unnest(ARRAY[cA, cB, cC, cD, cE, cF, cG, cH, cI, cJ, cK, cL, cM, cN, cO]) AS x;

  -- a. full pay of an unpaid cash bill
  PERFORM pg_temp.sell(k || 'A1', cA, 100, 'CASH', 0, '2026-11-01');
  PERFORM pg_temp.bill(k || 'A1', 0, 'UNPAID', 0, 0);
  PERFORM pg_temp.client(cA, 100, 0, 0);
  r := pg_temp.collect(k || 'PA', cA, 100, DATE '2026-11-05');
  PERFORM pg_temp.eqt('a answer', format('%s %s %s %s', r->>'allocated', r->>'unallocated', r->>'cash_sale_portion', r->>'payment_row_amount'), '100.00 0.00 0 100');
  PERFORM pg_temp.bill(k || 'A1', 100, 'PAID', 100, 0);
  PERFORM pg_temp.eqt('a spread', pg_temp.spread(k || 'PA'), 'A1:100.00');
  PERFORM pg_temp.eqt('a lastPaymentDate', (SELECT "lastPaymentDate" FROM public.sales WHERE id = k || 'A1'), '2026-11-05');
  PERFORM pg_temp.eq('a invoice', (SELECT paid_amount FROM public.invoices WHERE id = 'INV-' || k || 'A1'), 100);
  PERFORM pg_temp.client(cA, 0, 100, 1);
  PERFORM pg_temp.eq('a no sale receipt journal', (SELECT count(*) FROM public.gl_journals WHERE tenant_id = t AND reference_type = 'SALE_RECEIPT'), 0);
  ok := ok || 'a: cash bill 100 unpaid + collect 100 -> one receipt 100 on A1, bill PAID (receipt 100), no sale cash row, 1 cash row + 1 journal, owes 0'::text;

  -- b. split: cash 100 part paid 40, credit 50, cash 80 unpaid; collect 150
  PERFORM pg_temp.sell(k || 'B1', cB, 100, 'CASH', 40, '2026-11-01');
  PERFORM pg_temp.sell(k || 'B2', cB, 50, 'CREDIT', NULL, '2026-11-02');
  PERFORM pg_temp.sell(k || 'B3', cB, 80, 'CASH', 0, '2026-11-03');
  PERFORM pg_temp.client(cB, 190, 0, 0);
  r := pg_temp.collect(k || 'PB', cB, 150, DATE '2026-11-06');
  PERFORM pg_temp.bill(k || 'B1', 100, 'PAID', 60, 40);
  PERFORM pg_temp.bill(k || 'B2', 50, 'PAID', 50, 0);
  PERFORM pg_temp.bill(k || 'B3', 40, 'PARTIAL', 40, 0);
  PERFORM pg_temp.eqt('b spread', pg_temp.spread(k || 'PB'), 'B1:60.00,B2:50.00,B3:40.00');
  PERFORM pg_temp.client(cB, 40, 150, 1);
  ok := ok || 'b: 150 over cash 100 (40 at counter) / credit 50 / cash 80 -> 60+50+40, ONE receipt row, counter cash row 40 untouched, owes 40'::text;

  -- c. overpay -> advance; a later unpaid cash bill takes it at once
  PERFORM pg_temp.sell(k || 'C1', cC, 100, 'CASH', 0, '2026-11-01');
  r := pg_temp.collect(k || 'PC', cC, 150, DATE '2026-11-02');
  PERFORM pg_temp.eqt('c answer', format('%s %s', r->>'allocated', r->>'unallocated'), '100.00 50.00');
  PERFORM pg_temp.bill(k || 'C1', 100, 'PAID', 100, 0);
  PERFORM pg_temp.client(cC, -50, 150, 1);
  PERFORM pg_temp.sell(k || 'C2', cC, 30, 'UPI', 0, '2026-11-03');
  PERFORM pg_temp.bill(k || 'C2', 30, 'PAID', 30, 0);
  PERFORM pg_temp.eqt('c spread', pg_temp.spread(k || 'PC'), 'C1:100.00,C2:30.00');
  PERFORM pg_temp.client(cC, -20, 150, 1);
  ok := ok || 'c: collect 150 on a 100 bill -> PAID + advance 50 (owes -50); a later unpaid UPI bill 30 is paid from it at once (owes -20), no sale cash row'::text;

  -- d. edit down, then up past the bills
  PERFORM pg_temp.sell(k || 'D1', cD, 100, 'CASH', 0, '2026-11-01');
  PERFORM pg_temp.sell(k || 'D2', cD, 100, 'CASH', 0, '2026-11-02');
  r := pg_temp.collect(k || 'PD', cD, 120, DATE '2026-11-04');
  PERFORM pg_temp.bill(k || 'D1', 100, 'PAID', 100, 0);
  PERFORM pg_temp.bill(k || 'D2', 20, 'PARTIAL', 20, 0);
  PERFORM public.edit_client_payment(t, k || 'PD', 50, NULL, NULL, NULL);
  PERFORM pg_temp.bill(k || 'D1', 50, 'PARTIAL', 50, 0);
  PERFORM pg_temp.bill(k || 'D2', 0, 'UNPAID', 0, 0);
  PERFORM pg_temp.eqt('d spread down', pg_temp.spread(k || 'PD'), 'D1:50.00');
  PERFORM pg_temp.client(cD, 150, 50, 1);
  PERFORM public.edit_client_payment(t, k || 'PD', 250, NULL, NULL, NULL);
  PERFORM pg_temp.bill(k || 'D1', 100, 'PAID', 100, 0);
  PERFORM pg_temp.bill(k || 'D2', 100, 'PAID', 100, 0);
  PERFORM pg_temp.client(cD, -50, 250, 1);
  ok := ok || 'd: 120 over 100+100 -> 100/20; edit to 50 -> 50/0 (owes 150); edit to 250 -> both PAID, advance 50; one cash row + one journal throughout'::text;

  -- e. edit date and method
  PERFORM pg_temp.sell(k || 'E1', cE, 100, 'CASH', 0, '2026-11-01');
  r := pg_temp.collect(k || 'PE', cE, 100, DATE '2026-11-05');
  PERFORM public.edit_client_payment(t, k || 'PE', 100, 'UPI', DATE '2026-11-07', NULL);
  PERFORM pg_temp.eqt('e cash row', (SELECT string_agg(date::text || ' ' || mode || ' ' || account_id, ';') FROM public.account_transactions WHERE ref_type = 'PAYMENT' AND ref_id = k || 'PE'), '2026-11-07 UPI ' || k || 'UPI');
  PERFORM pg_temp.eqt('e journal date', (SELECT string_agg(date::date::text, ';') FROM public.gl_journals WHERE reference_type = 'PAYMENT' AND reference_id = k || 'PE'), '2026-11-07');
  PERFORM pg_temp.bill(k || 'E1', 100, 'PAID', 100, 0);
  PERFORM pg_temp.client(cE, 0, 100, 1);
  ok := ok || 'e: edit date 05 -> 07 and Cash -> UPI: one cash-book row, now 07 on the UPI account; one journal dated 07; bill unchanged'::text;

  -- f. delete the receipt
  PERFORM pg_temp.sell(k || 'F1', cF, 100, 'CASH', 30, '2026-11-01');
  r := pg_temp.collect(k || 'PF', cF, 70, DATE '2026-11-03');
  PERFORM pg_temp.bill(k || 'F1', 100, 'PAID', 70, 30);
  PERFORM public.delete_client_payment(t, k || 'PF');
  PERFORM pg_temp.bill(k || 'F1', 30, 'PARTIAL', 0, 30);
  PERFORM pg_temp.client(cF, 70, 0, 0);
  ok := ok || 'f: bill 100 (30 at counter) + receipt 70 -> PAID; delete the receipt -> 30 PARTIAL, counter cash 30 kept, receipt cash row + journal gone, owes 70'::text;

  -- g. bill voided, then the other deleted, after the payment
  PERFORM pg_temp.sell(k || 'G1', cG, 100, 'CASH', 0, '2026-11-01');
  PERFORM pg_temp.sell(k || 'G2', cG, 100, 'CASH', 0, '2026-11-02');
  r := pg_temp.collect(k || 'PG', cG, 100, DATE '2026-11-03');
  PERFORM pg_temp.bill(k || 'G1', 100, 'PAID', 100, 0);
  PERFORM public.void_sale(k || 'G1', 'cr test', u);
  PERFORM pg_temp.bill(k || 'G1', 0, 'VOIDED', 0, 0);
  PERFORM pg_temp.bill(k || 'G2', 100, 'PAID', 100, 0);
  PERFORM pg_temp.eqt('g spread after void', pg_temp.spread(k || 'PG'), 'G2:100.00');
  PERFORM pg_temp.client(cG, 0, 100, 1);
  PERFORM public.delete_sale(k || 'G2', t, u);
  SELECT receipt_paid INTO v FROM public.sales WHERE id = k || 'G2';
  PERFORM pg_temp.eq('g deleted bill receipt part', v, 0);
  PERFORM pg_temp.eqt('g spread after delete', pg_temp.spread(k || 'PG'), '');
  PERFORM pg_temp.client(cG, -100, 100, 1);
  ok := ok || 'g: receipt 100 on G1; void G1 -> money moves to G2 (G1 0 VOIDED); delete G2 -> receipt is an advance (owes -100); cash row stays 100'::text;

  -- h. a sales return on a bill a receipt paid
  PERFORM pg_temp.sell(k || 'H1', cH, 100, 'CASH', 0, '2026-11-01');
  r := pg_temp.collect(k || 'PH', cH, 100, DATE '2026-11-02');
  PERFORM public.process_sales_return(k || 'R1', t, k || 'H1', 'INV-' || k || 'H1', cH, 'cr client', '[]'::jsonb, 40, 'cr test', DATE '2026-11-03');
  PERFORM pg_temp.bill(k || 'H1', 100, 'PAID', 100, 0);
  PERFORM pg_temp.client(cH, -40, 100, 1);
  ok := ok || 'h: bill paid by a receipt, then a return 40 -> bill stays PAID, owes -40 (return credit), stored = _client_balance'::text;

  -- i. the same op id twice
  PERFORM pg_temp.sell(k || 'I1', cI, 100, 'CASH', 0, '2026-11-01');
  r := pg_temp.collect(k || 'PI', cI, 60, DATE '2026-11-02');
  r := pg_temp.collect(k || 'PI', cI, 60, DATE '2026-11-02');
  PERFORM pg_temp.eqt('i duplicate', r->>'duplicate', 'true');
  PERFORM pg_temp.bill(k || 'I1', 60, 'PARTIAL', 60, 0);
  PERFORM pg_temp.client(cI, 40, 60, 1);
  ok := ok || 'i: same op id sent twice -> second answers duplicate, one receipt 60'::text;

  -- j. the old call shape: five named params, the rest defaulted
  PERFORM pg_temp.sell(k || 'J1', cJ, 100, 'CASH', 0, '2026-11-01');
  r := public.settle_client_payment(p_id => k || 'PJ', p_tenant_id => t, p_client_id => cJ, p_amount => 100, p_date => DATE '2026-11-02');
  PERFORM pg_temp.eqt('j method default', (SELECT payment_method FROM public.client_payments WHERE id = k || 'PJ'), 'CASH');
  PERFORM pg_temp.bill(k || 'J1', 100, 'PAID', 100, 0);
  PERFORM pg_temp.client(cJ, 0, 100, 1);
  PERFORM pg_temp.eq('j one signature', (SELECT count(*) FROM pg_proc WHERE proname = 'settle_client_payment' AND pronamespace = 'public'::regnamespace), 1);
  ok := ok || 'j: settle_client_payment with 5 named params (as the oldest queued ops) works, method CASH; one signature'::text;

  -- k. receipts from before 20270132 keep paying credit bills only
  PERFORM pg_temp.sell(k || 'K1', cK, 100, 'CASH', 0, '2026-11-01');
  PERFORM pg_temp.sell(k || 'K2', cK, 50, 'CREDIT', 20, '2026-11-02');   -- CP- row, old style
  PERFORM pg_temp.eqt('k CP row is old style', (SELECT COALESCE(allocated_to::text, 'NULL') FROM public.client_payments WHERE id = 'CP-' || k || 'K2'), 'NULL');
  INSERT INTO public.client_payments (id, tenant_id, client_id, amount, date, payment_method)
  VALUES (k || 'PK0', t, cK, 100, '2026-11-02', 'CASH');                 -- an old advance
  PERFORM pg_temp.bill(k || 'K1', 0, 'UNPAID', 0, 0);
  PERFORM pg_temp.bill(k || 'K2', 50, 'PAID', 0, 0);
  PERFORM pg_temp.client(cK, 30, 120, 2);
  r := pg_temp.collect(k || 'PK1', cK, 60, DATE '2026-11-04');
  PERFORM pg_temp.bill(k || 'K1', 60, 'PARTIAL', 60, 0);
  PERFORM pg_temp.bill(k || 'K2', 50, 'PAID', 0, 0);
  PERFORM pg_temp.client(cK, -30, 180, 3);
  ok := ok || 'k: old receipts (CP- 20 + advance 100) still go to the credit bill only and leave the cash bill UNPAID (owes 30, as before); a new 60 goes to the cash bill (owes -30)'::text;

  -- l. one-bill Record payment on a cash bill of a client: pinned
  PERFORM pg_temp.sell(k || 'L1', cL, 100, 'CASH', 0, '2026-11-01');
  PERFORM pg_temp.sell(k || 'L2', cL, 100, 'CARD', 0, '2026-11-02');
  r := public.settle_sale_payment(k || 'L2', 70, t, NULL, DATE '2026-11-05');
  PERFORM pg_temp.eqt('l answer', format('%s %s %s', r->>'paid_amount', r->>'status', r->>'recorded'), '70.00 PARTIAL 70.00');
  PERFORM pg_temp.bill(k || 'L1', 0, 'UNPAID', 0, 0);
  PERFORM pg_temp.bill(k || 'L2', 70, 'PARTIAL', 70, 0);
  PERFORM pg_temp.eqt('l receipt', (SELECT payment_method || ' ' || for_sale_id FROM public.client_payments WHERE id = r->>'payment_id'), 'CARD ' || k || 'L2');
  PERFORM pg_temp.client(cL, 130, 70, 1);
  r := public.settle_sale_payment(k || 'L2', 100, t, 'CASH', DATE '2026-11-06');
  PERFORM pg_temp.eq('l capped', (r->>'recorded')::numeric, 30);
  PERFORM pg_temp.bill(k || 'L2', 100, 'PAID', 100, 0);
  -- walk-in: the old path
  PERFORM pg_temp.sell(k || 'W1', NULL, 100, 'CASH', 40, '2026-11-01');
  r := public.settle_sale_payment(k || 'W1', 60, t, 'CASH', DATE '2026-11-03');
  PERFORM pg_temp.eqt('l walk-in', format('%s %s %s', r->>'paid_amount', r->>'status', COALESCE(r->>'recorded', 'none')), '100.00 PAID '
    || CASE WHEN (SELECT prosrc LIKE '%20270240%' FROM pg_proc WHERE oid = 'public.settle_sale_payment'::regproc) THEN '60.00' ELSE 'none' END);  -- 20270240 answers it
  PERFORM pg_temp.bill(k || 'W1', 100, 'PAID', 0, 100);
  ok := ok || 'l: Record payment 70 on the NEWER card bill -> lands on that bill (pinned), method CARD; a 2nd 100 capped at 30; walk-in bill: old path (sale cash rows 100)'::text;

  -- m. Day Book for the collection day: the money is one client receipt
  PERFORM pg_temp.sell(k || 'M1', cM, 500, 'CASH', 0, '2026-11-10');
  r := pg_temp.collect(k || 'PM', cM, 500, DATE '2026-11-12');
  SELECT COALESCE(sum(amount), 0) INTO v FROM public.account_transactions
   WHERE tenant_id = t AND date = DATE '2026-11-12' AND direction = 'IN' AND ref_type = 'SALE';
  SELECT COALESCE(sum(amount), 0) INTO v2 FROM public.client_payments
   WHERE tenant_id = t AND date = '2026-11-12' AND deleted_at IS NULL;
  PERFORM pg_temp.eq('m day sale receipts', v, 0);
  PERFORM pg_temp.eq('m day collections', v2, 500);
  SELECT COALESCE(sum(amount), 0) INTO v FROM public.account_transactions
   WHERE tenant_id = t AND date = DATE '2026-11-12' AND direction = 'IN';
  PERFORM pg_temp.eq('m day cash book in', v, 500);
  SELECT COALESCE(sum(amount), 0) INTO v FROM public.account_transactions
   WHERE tenant_id = t AND date = DATE '2026-11-10' AND direction = 'IN';
  PERFORM pg_temp.eq('m bill day cash book in', v, 0);
  ok := ok || 'm: bill 500 on the 10th, collected on the 12th: 12th = 0 sale receipts + 500 collections (cash book 500); 10th cash book 0'::text;

  -- n. edit_sale on a bill carrying receipt money (date moved, same paid)
  PERFORM pg_temp.sell(k || 'N1', cN, 100, 'CASH', 30, '2026-11-01');
  r := pg_temp.collect(k || 'PN', cN, 50, DATE '2026-11-03');
  PERFORM pg_temp.bill(k || 'N1', 80, 'PARTIAL', 50, 30);
  PERFORM public.edit_sale(p_id => k || 'N1', p_items => '[]'::jsonb, p_total_amount => 100, p_payment_method => 'CASH',
    p_payment_status => 'PARTIAL', p_paid_amount => 80, p_date => '2026-11-02', p_shop_id => cN, p_user_id => u, p_tenant_id => t);
  PERFORM pg_temp.bill(k || 'N1', 80, 'PARTIAL', 50, 30);
  PERFORM pg_temp.client(cN, 20, 50, 1);
  -- the total cut below what is paid: since 20270233 the bill's own (counter)
  -- money stays (it was really taken at the till) and the receipt gives way:
  -- 30 of it stays on the bill, 20 re-spreads (no other open bill: the
  -- client's advance). Before, the counter part gave way (30 -> 10) and 20 of
  -- till cash left the cash book.
  PERFORM public.edit_sale(p_id => k || 'N1', p_items => '[]'::jsonb, p_total_amount => 60, p_payment_method => 'CASH',
    p_payment_status => 'PAID', p_paid_amount => 80, p_date => '2026-11-02', p_shop_id => cN, p_user_id => u, p_tenant_id => t);
  PERFORM pg_temp.bill(k || 'N1', 60, 'PAID', 30, 30);
  PERFORM pg_temp.client(cN, -20, 50, 1);
  ok := ok || 'n: edit_sale on a bill 100 (30 counter + 50 receipt): date moved -> cash book still 30; total cut to 60 -> counter 30 stays, receipt 50 -> 30, 20 is advance (owes -20) (20270233)'::text;

  -- o. restore guard
  PERFORM set_config('app.restoring', 'on', true);
  INSERT INTO public.sales (id, tenant_id, "shopId", items, "totalAmount", "paymentMethod", "paymentStatus", "paidAmount", receipt_paid, date)
  VALUES (k || 'O1', t, cO, '[]'::jsonb, 50, 'CASH', 'PAID', 50, 50, '2026-11-02');
  INSERT INTO public.client_payments (id, tenant_id, client_id, amount, date, payment_method, allocated_to)
  VALUES (k || 'PO', t, cO, 50, '2026-11-02', 'CASH', jsonb_build_array(jsonb_build_object('sale_id', k || 'O1', 'amount', 50)));
  PERFORM set_config('app.restoring', '', true);
  PERFORM pg_temp.eq('o no cash rows', (SELECT count(*) FROM public.account_transactions WHERE ref_id IN (k || 'O1', k || 'PO')), 0);
  PERFORM pg_temp.eqt('o spread as written', pg_temp.spread(k || 'PO'), 'O1:50');
  PERFORM pg_temp.eq('o client untouched', (SELECT outstanding_balance FROM public.clients WHERE id = cO), 0);
  ok := ok || 'o: restoring on: a bill with receipt money and its receipt put back as written, nothing posted or re-spread'::text;

  -- z. whole shop: one count of every rupee
  SELECT COALESCE(sum(CASE WHEN direction = 'OUT' THEN -amount ELSE amount END), 0) INTO v
    FROM public.account_transactions WHERE tenant_id = t;
  SELECT COALESCE(sum(l.debit) - sum(l.credit), 0) INTO v2
    FROM public.gl_lines l JOIN public.gl_accounts ga ON ga.id = l.account_id
   WHERE l.tenant_id = t AND ga.code = '1000';
  PERFORM pg_temp.eq('z cash book = GL cash', v, v2);
  -- money in the cash book: counter 40+30+30+40 (B1,F1,N1 kept by 20270233,W1) + W1 later 60
  -- + receipts A100 B150 C150 D250 E100 G100 H100 I60 J100 K(20+100+60) L(70+30) M500 N50
  PERFORM pg_temp.eq('z money received', v, 40 + 30 + 30 + 40 + 60
    + 100 + 150 + 150 + 250 + 100 + 100 + 100 + 60 + 100 + 180 + 100 + 500 + 50);
  PERFORM pg_temp.eq('z audit_sale_ledger', (SELECT count(*) FROM public.audit_sale_ledger(t)), 0);
  SELECT count(*) INTO n FROM public.clients c
   WHERE c.tenant_id = t AND c.id <> cO
     AND c.outstanding_balance IS DISTINCT FROM public._client_balance(t, c.id);
  PERFORM pg_temp.eq('z stored = definition', n, 0);
  SELECT count(*) INTO n FROM public.gl_journals g
   WHERE g.tenant_id = t
     AND (SELECT sum(debit) - sum(credit) FROM public.gl_lines WHERE journal_id = g.id) <> 0;
  PERFORM pg_temp.eq('z journals balance', n, 0);
  ok := ok || format('z: cash book %s = GL cash = money received; audit_sale_ledger clean; every stored balance = _client_balance; every journal balances', v);

  RAISE EXCEPTION 'ALL OK (% checks): %', cardinality(ok), array_to_string(ok, ' || ');
END
$t$;
