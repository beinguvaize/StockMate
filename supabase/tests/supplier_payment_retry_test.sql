-- ==============================================================
-- Supplier payment retry test: the same p_id twice is one payment
-- ==============================================================
-- Exercises 20261130_supplier_payment_safe_to_retry.sql.
--
-- A dropped connection after the server committed makes the owner press Pay
-- again with the same p_id. That second call must return what the first did
-- (void) and write nothing: no second supplier_payments row, no second drop
-- in the supplier balance, no second allocation to the bill.
--
-- Cases
--   1. REPEAT   pay Rs 300 against a Rs 500 credit bill with id A, then call
--               again with id A. Compared to CONTROL (id B, called once on a
--               twin supplier): same rows, same paid_amount, same balance.
--   2. CLAIM    exactly one processed_ops row for id A.
--   3. LEGACY   a payment made before the guard has a row but no claim. A
--               replay of it must also write nothing.
--   4. FRESH    a different id for the same supplier still pays (the guard
--               does not swallow genuine second payments).
--
-- Self-contained and side-effect-free: it creates a throwaway tenant inside
-- BEGIN / ROLLBACK, so it never touches a real shop. Fails loud with RAISE
-- EXCEPTION; emits 'OK:' notices per passing case.
--
-- Run (dev only):
--   psql "<dev conn>" -f supabase/tests/supplier_payment_retry_test.sql
-- or via the Supabase MCP execute_sql.

BEGIN;

DO $test$
DECLARE
  k_tenant uuid;
  v_n int; v_paid numeric; v_bal numeric;
  c_n int; c_paid numeric; c_bal numeric;
  v_claims int;
BEGIN
  INSERT INTO public.tenants (name, slug)
  VALUES ('Retry test shop', 'retry-test-' || substr(md5(random()::text), 1, 8))
  RETURNING id INTO k_tenant;

  INSERT INTO public.suppliers (id, tenant_id, name, balance) VALUES
    ('RT-SUP-R', k_tenant, 'Replay supplier', 500),
    ('RT-SUP-C', k_tenant, 'Control supplier', 500);

  INSERT INTO public.purchases (id, tenant_id, supplier_id, total_amount, paid_amount, payment_type, date) VALUES
    ('RT-PUR-R', k_tenant, 'RT-SUP-R', 500, 0, 'CREDIT', CURRENT_DATE),
    ('RT-PUR-C', k_tenant, 'RT-SUP-C', 500, 0, 'CREDIT', CURRENT_DATE);

  -- 1. REPEAT vs CONTROL
  PERFORM public.settle_supplier_payment('RT-PAY-A', k_tenant, 'RT-SUP-R', 300, 'CASH', CURRENT_DATE, NULL, NULL);
  PERFORM public.settle_supplier_payment('RT-PAY-A', k_tenant, 'RT-SUP-R', 300, 'CASH', CURRENT_DATE, NULL, NULL);
  PERFORM public.settle_supplier_payment('RT-PAY-B', k_tenant, 'RT-SUP-C', 300, 'CASH', CURRENT_DATE, NULL, NULL);

  SELECT count(*) INTO v_n FROM public.supplier_payments WHERE tenant_id = k_tenant AND supplier_id = 'RT-SUP-R' AND deleted_at IS NULL;
  SELECT count(*) INTO c_n FROM public.supplier_payments WHERE tenant_id = k_tenant AND supplier_id = 'RT-SUP-C' AND deleted_at IS NULL;
  SELECT paid_amount INTO v_paid FROM public.purchases WHERE id = 'RT-PUR-R';
  SELECT paid_amount INTO c_paid FROM public.purchases WHERE id = 'RT-PUR-C';
  SELECT balance INTO v_bal FROM public.suppliers WHERE id = 'RT-SUP-R' AND tenant_id = k_tenant;
  SELECT balance INTO c_bal FROM public.suppliers WHERE id = 'RT-SUP-C' AND tenant_id = k_tenant;

  IF v_n <> c_n OR v_n <> 1 THEN
    RAISE EXCEPTION 'REPEAT: % payment rows after two calls (control %), expected 1', v_n, c_n;
  END IF;
  IF v_paid <> c_paid OR v_paid <> 300 THEN
    RAISE EXCEPTION 'REPEAT: bill paid % (control %), expected 300', v_paid, c_paid;
  END IF;
  IF v_bal <> c_bal OR v_bal <> 200 THEN
    RAISE EXCEPTION 'REPEAT: balance % (control %), expected 200', v_bal, c_bal;
  END IF;
  RAISE NOTICE 'OK: same p_id twice = one payment (rows %, paid %, balance %)', v_n, v_paid, v_bal;

  -- 2. CLAIM
  SELECT count(*) INTO v_claims FROM public.processed_ops
   WHERE fn = 'settle_supplier_payment' AND op_id = k_tenant::text || ':RT-PAY-A';
  IF v_claims <> 1 THEN
    RAISE EXCEPTION 'CLAIM: % processed_ops rows for RT-PAY-A, expected 1', v_claims;
  END IF;
  RAISE NOTICE 'OK: one claim row';

  -- 3. LEGACY: a row that predates the guard, with no claim.
  INSERT INTO public.supplier_payments (id, tenant_id, supplier_id, supplier_name, amount, payment_method, date, purchase_id)
  VALUES ('RT-PAY-OLD', k_tenant, 'RT-SUP-C', 'Control supplier', 50, 'CASH', CURRENT_DATE, 'RT-PUR-C');
  PERFORM public.settle_supplier_payment('RT-PAY-OLD', k_tenant, 'RT-SUP-C', 50, 'CASH', CURRENT_DATE, NULL, NULL);
  SELECT balance INTO c_bal FROM public.suppliers WHERE id = 'RT-SUP-C' AND tenant_id = k_tenant;
  SELECT count(*) INTO c_n FROM public.supplier_payments WHERE tenant_id = k_tenant AND id LIKE 'RT-PAY-OLD%';
  IF c_bal <> 200 OR c_n <> 1 THEN
    RAISE EXCEPTION 'LEGACY: replay of a pre-guard payment wrote (balance %, rows %)', c_bal, c_n;
  END IF;
  RAISE NOTICE 'OK: replay of a pre-guard payment writes nothing';

  -- 4. FRESH id still pays.
  PERFORM public.settle_supplier_payment('RT-PAY-A2', k_tenant, 'RT-SUP-R', 100, 'CASH', CURRENT_DATE, NULL, NULL);
  SELECT paid_amount INTO v_paid FROM public.purchases WHERE id = 'RT-PUR-R';
  SELECT balance INTO v_bal FROM public.suppliers WHERE id = 'RT-SUP-R' AND tenant_id = k_tenant;
  IF v_paid <> 400 OR v_bal <> 100 THEN
    RAISE EXCEPTION 'FRESH: a new id did not pay (paid %, balance %)', v_paid, v_bal;
  END IF;
  RAISE NOTICE 'OK: a new id is a new payment';

  RAISE NOTICE 'supplier_payment_retry_test: all cases passed';
END
$test$;

ROLLBACK;
