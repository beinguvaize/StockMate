-- ==============================================================
-- REPAIR (NOT APPLIED; owner's call): past loan EMIs of the DEMO shop only
-- ==============================================================
-- Needs 20270220 first. Touches one shop: 3d666d92-f5b4-44c3-a811-270557ad2fc6.
-- Prod read-only count (17 Dec): 7 LOAN_EMI rows; their interest was paid
-- out twice, 2,569 in all. This file stops if it finds anything else.
--
-- What it does, in one transaction:
--   1. Snapshots, kept until the owner drops them:
--        public._repair_20270220_txn  the EXPENSE cash rows it removes
--        public._repair_20270220_exp  the interest expenses it re-marks
--        public._repair_20270220_emi  the LOAN_EMI row ids it posts
--   2. Each payEMI interest expense ("Loan interest · <loan>", Interest) is
--      re-marked payment_method LOAN_EMI. post_expense_to_ledger then removes
--      its second cash/bank OUT row, and gl_post_expenses re-posts it
--      Dr 5200 / Cr 2300 (interest accrued on the loan) instead of Cr 1000.
--   3. Each LOAN_EMI row gets its journal (Dr 2300 / Cr 1000) through the
--      20270220 trigger (a no-op UPDATE re-posts it).
-- After: cash book and GL cash each go up by the interest that was paid
-- twice; P&L unchanged (interest still counted once); 2300 carries the
-- principal paid.
-- Undo: supabase/tests/pay_loan_emi_repair_demo_undo.sql.

SET lock_timeout = '10s';
BEGIN;

DO $repair$
DECLARE
  v_tenant      uuid    := '3d666d92-f5b4-44c3-a811-270557ad2fc6';
  v_want_emis   int     := 7;
  v_want_double numeric := 2569;
  v_emis int; v_exp int; v_double numeric; v_left int; v_j int; v_bad int;
  v_cash_before numeric; v_cash_after numeric;
BEGIN
  IF to_regprocedure('public.pay_loan_emi(text,text,text,numeric,date,text)') IS NULL THEN
    RAISE EXCEPTION 'repair: apply 20270220 first';
  END IF;
  IF to_regclass('public._repair_20270220_txn') IS NOT NULL THEN
    RAISE EXCEPTION 'repair: already run (snapshot tables exist)';
  END IF;
  PERFORM public.gl_loans_account(v_tenant);

  CREATE TABLE public._repair_20270220_emi AS
    SELECT t.* FROM public.account_transactions t
     WHERE t.tenant_id = v_tenant AND t.ref_type = 'LOAN_EMI';
  CREATE TABLE public._repair_20270220_exp AS
    SELECT e.* FROM public.expenses e
     WHERE e.tenant_id = v_tenant AND e.deleted_at IS NULL AND e.category = 'Interest'
       AND left(e.note, length('Loan interest · ')) = 'Loan interest · '
       AND upper(e.payment_method) <> 'LOAN_EMI';
  CREATE TABLE public._repair_20270220_txn AS
    SELECT t.* FROM public.account_transactions t
     WHERE t.tenant_id = v_tenant AND t.ref_type = 'EXPENSE' AND t.direction = 'OUT'
       AND t.ref_id IN (SELECT id FROM public._repair_20270220_exp);
  REVOKE ALL ON public._repair_20270220_emi, public._repair_20270220_exp, public._repair_20270220_txn FROM PUBLIC, anon, authenticated;

  SELECT count(*) INTO v_emis FROM public._repair_20270220_emi;
  SELECT count(*) INTO v_exp FROM public._repair_20270220_exp;
  SELECT COALESCE(sum(amount), 0) INTO v_double FROM public._repair_20270220_txn;
  IF v_emis <> v_want_emis OR v_double <> v_want_double THEN
    RAISE EXCEPTION 'repair: expected % EMIs and % paid twice, found % EMIs, % interest expenses, % paid twice; nothing changed',
      v_want_emis, v_want_double, v_emis, v_exp, v_double;
  END IF;
  -- Every interest expense must sit on the date of one of this shop's EMIs.
  SELECT count(*) INTO v_bad FROM public._repair_20270220_exp e
   WHERE NOT EXISTS (SELECT 1 FROM public._repair_20270220_emi m WHERE m.date::text = left(e.date, 10));
  IF v_bad > 0 THEN
    RAISE EXCEPTION 'repair: % interest expenses have no EMI on their date; nothing changed', v_bad;
  END IF;

  SELECT COALESCE(sum(l.credit - l.debit), 0) INTO v_cash_before
    FROM public.gl_lines l WHERE l.tenant_id = v_tenant AND l.account_id = public.gl_account_id(v_tenant, '1000');

  -- 2. interest: no second cash row; accrues on the loan
  PERFORM set_config('app.loan_emi', 'on', true);
  UPDATE public.expenses SET payment_method = 'LOAN_EMI'
   WHERE tenant_id = v_tenant AND id IN (SELECT id FROM public._repair_20270220_exp);
  PERFORM set_config('app.loan_emi', '', true);

  -- 3. EMI journals
  UPDATE public.account_transactions SET note = note
   WHERE tenant_id = v_tenant AND ref_type = 'LOAN_EMI' AND id IN (SELECT id FROM public._repair_20270220_emi);

  -- checks
  SELECT count(*) INTO v_left FROM public.account_transactions
   WHERE tenant_id = v_tenant AND ref_type = 'EXPENSE' AND ref_id IN (SELECT id FROM public._repair_20270220_exp);
  SELECT count(*) INTO v_j FROM public.gl_journals
   WHERE tenant_id = v_tenant AND reference_type = 'LOAN_EMI' AND reference_id IN (SELECT id FROM public._repair_20270220_emi);
  SELECT COALESCE(sum(l.credit - l.debit), 0) INTO v_cash_after
    FROM public.gl_lines l WHERE l.tenant_id = v_tenant AND l.account_id = public.gl_account_id(v_tenant, '1000');
  SELECT count(*) INTO v_bad FROM (
    SELECT l.journal_id FROM public.gl_lines l WHERE l.tenant_id = v_tenant GROUP BY 1 HAVING sum(l.debit) <> sum(l.credit)) x;
  IF v_left <> 0 OR v_j <> v_emis OR v_bad <> 0
     OR v_cash_after - v_cash_before
        <> (SELECT COALESCE(sum(amount), 0) FROM public._repair_20270220_emi WHERE direction = 'OUT')
           - (SELECT COALESCE(sum(amount), 0) FROM public._repair_20270220_exp) THEN
    RAISE EXCEPTION 'repair self-check failed: cash rows left %, EMI journals %, unbalanced %, GL cash credit change % (want EMIs - interest)',
      v_left, v_j, v_bad, v_cash_after - v_cash_before;
  END IF;
  RAISE NOTICE 'repair done: % EMIs posted, % interest expenses re-marked, % cash paid twice removed', v_emis, v_exp, v_double;
END
$repair$;

COMMIT;
