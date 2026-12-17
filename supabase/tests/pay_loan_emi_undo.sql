-- ==============================================================
-- UNDO 20270220 pay_loan_emi (exact reverse; one transaction)
-- ==============================================================
-- Refuses while rows made under 20270220 exist (LOAN_EMI interest expenses,
-- LOAN_EMI journals, lines on 2300): the old bodies would read them
-- differently (a LOAN_EMI expense would be paid from BANK again). Decide
-- those rows first; this file does not guess.
-- Then: the three changed bodies go back by reverse anchor swaps, the new
-- trigger and functions are dropped, and unused 2300 accounts are removed.

SET lock_timeout = '10s';
BEGIN;

DO $pre$
DECLARE v_e int; v_j int; v_l int;
BEGIN
  SELECT count(*) INTO v_e FROM public.expenses WHERE upper(payment_method) = 'LOAN_EMI';
  SELECT count(*) INTO v_j FROM public.gl_journals WHERE reference_type = 'LOAN_EMI';
  SELECT count(*) INTO v_l FROM public.gl_lines l JOIN public.gl_accounts a ON a.id = l.account_id WHERE a.code = '2300';
  IF v_e + v_j + v_l > 0 THEN
    RAISE EXCEPTION 'undo 20270220: % LOAN_EMI expenses, % LOAN_EMI journals, % lines on 2300 exist; decide them first', v_e, v_j, v_l;
  END IF;
END
$pre$;

CREATE FUNCTION pg_temp.emi_unswap(p_src text, p_from text, p_to text, p_what text)
RETURNS text LANGUAGE plpgsql AS $$
DECLARE v_n int := (length(p_src) - length(replace(p_src, p_from, ''))) / length(p_from);
BEGIN
  IF v_n <> 1 THEN
    RAISE EXCEPTION 'undo 20270220: anchor "%" found % times', p_what, v_n;
  END IF;
  RETURN replace(p_src, p_from, p_to);
END $$;

DROP TRIGGER trg_gl_loan_payments ON public.account_transactions;
DROP FUNCTION public.gl_post_loan_payments();
DROP FUNCTION public.pay_loan_emi(text, text, text, numeric, date, text);

DO $undo$
DECLARE v_def text;
BEGIN
  v_def := pg_get_functiondef('public.post_expense_to_ledger()'::regprocedure);
  v_def := pg_temp.emi_unswap(v_def,
    E'  -- loan EMI interest (20270220): written only by pay_loan_emi, and never\n'
    '  -- switched to a cash/bank method afterwards (it would be paid twice).\n'
    '  IF upper(COALESCE(NEW.payment_method, '''')) = ''LOAN_EMI''\n'
    '     AND (TG_OP = ''INSERT'' OR upper(COALESCE(OLD.payment_method, '''')) <> ''LOAN_EMI'')\n'
    '     AND COALESCE(current_setting(''app.loan_emi'', true), '''') <> ''on'' THEN\n'
    '    RAISE EXCEPTION USING MESSAGE = ''Loan interest is recorded by paying the EMI on the loan account, not as an expense.'',\n'
    '      HINT = ''LOAN_EMI_ONLY_BY_PAYMENT'', ERRCODE = ''42501'';\n'
    '  END IF;\n'
    '  IF TG_OP = ''UPDATE'' AND upper(COALESCE(OLD.payment_method, '''')) = ''LOAN_EMI''\n'
    '     AND upper(COALESCE(NEW.payment_method, '''')) <> ''LOAN_EMI'' THEN\n'
    '    RAISE EXCEPTION USING MESSAGE = ''This interest was paid with its loan EMI. It cannot be paid again from cash or bank.'',\n'
    '      HINT = ''LOAN_EMI_METHOD_FIXED'', ERRCODE = ''23514'';\n'
    '  END IF;\n\n',
    '', 'post_expense_to_ledger guard');
  v_def := pg_temp.emi_unswap(v_def,
    E'  -- loan EMI interest (20270220): the cash left once, with the EMI.\n'
    '  IF v_method = ''LOAN_EMI'' THEN RETURN NEW; END IF;\n',
    '', 'post_expense_to_ledger skip');
  EXECUTE v_def;

  v_def := pg_get_functiondef('public.gl_post_expenses()'::regprocedure);
  v_def := pg_temp.emi_unswap(v_def,
    E'      -- loan EMI interest (20270220): accrues on the loan; the EMI pays it.\n'
    '      WHEN ''LOAN_EMI'' THEN ''2300''\n',
    '', 'gl_post_expenses credit');
  EXECUTE v_def;

  v_def := pg_get_functiondef('public.seed_tenant_chart_of_accounts()'::regprocedure);
  v_def := pg_temp.emi_unswap(v_def,
    E'        (NEW.id, ''2300'', ''Loans Payable'', ''LIABILITY'', ''Non-Current Liabilities'', ''CREDIT''),\n',
    '', 'seed 2300 row');
  EXECUTE v_def;
END
$undo$;

DELETE FROM public.gl_accounts a WHERE a.code = '2300' AND a.name = 'Loans Payable'
   AND NOT EXISTS (SELECT 1 FROM public.gl_lines l WHERE l.account_id = a.id);
DROP FUNCTION public.gl_loans_account(uuid);

DO $post$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_proc WHERE pronamespace = 'public'::regnamespace
              AND (prosrc LIKE '%20270220%') AND proname IN ('post_expense_to_ledger', 'gl_post_expenses', 'seed_tenant_chart_of_accounts')) THEN
    RAISE EXCEPTION 'undo 20270220: a body still carries 20270220';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_proc WHERE prosrc LIKE '%''2300'', ''Loans Payable''%' AND proname = 'seed_tenant_chart_of_accounts') THEN
    RAISE EXCEPTION 'undo 20270220: seed still adds 2300';
  END IF;
END
$post$;

COMMIT;
