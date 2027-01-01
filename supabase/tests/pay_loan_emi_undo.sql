-- ==============================================================
-- UNDO 20270220 pay_loan_emi (exact reverse; one statement)
-- ==============================================================
-- Refuses while rows made under 20270220 exist (LOAN_EMI interest expenses,
-- EMI rows ATX-EMI-*, LOAN_EMI journals, lines on 2300, undo-log rows): the
-- old bodies would read them differently (a LOAN_EMI expense would be paid
-- from BANK again). Decide those rows first; this file does not guess.
-- Then: the four changed bodies go back by reverse anchor swaps
-- (_restore_optional_tables loses loan_emi_reversals), the triggers,
-- functions and undo log are dropped, and unused 2300 accounts are removed.
-- One DO block: all or nothing.

DO $undo$
DECLARE
  v_def text;
  v_e int; v_t int; v_j int; v_l int; v_r int;
BEGIN
  PERFORM set_config('lock_timeout', '10s', true);
  SELECT count(*) INTO v_e FROM public.expenses WHERE upper(btrim(payment_method)) = 'LOAN_EMI';
  SELECT count(*) INTO v_t FROM public.account_transactions WHERE id LIKE 'ATX-EMI-%';
  SELECT count(*) INTO v_j FROM public.gl_journals WHERE reference_type = 'LOAN_EMI';
  SELECT count(*) INTO v_l FROM public.gl_lines l JOIN public.gl_accounts a ON a.id = l.account_id WHERE a.code = '2300';
  SELECT count(*) INTO v_r FROM public.loan_emi_reversals;
  IF v_e + v_t + v_j + v_l + v_r > 0 THEN
    RAISE EXCEPTION 'undo 20270220: % LOAN_EMI expenses, % EMI rows, % LOAN_EMI journals, % lines on 2300, % undo-log rows exist; decide them first',
      v_e, v_t, v_j, v_l, v_r;
  END IF;

  EXECUTE $ddl$
    CREATE FUNCTION pg_temp.emi_unswap(p_src text, p_from text, p_to text, p_what text)
    RETURNS text LANGUAGE plpgsql AS $f$
    DECLARE v_n int := (length(p_src) - length(replace(p_src, p_from, ''))) / length(p_from);
    BEGIN
      IF v_n <> 1 THEN
        RAISE EXCEPTION 'undo 20270220: anchor "%" found % times', p_what, v_n;
      END IF;
      RETURN replace(p_src, p_from, p_to);
    END $f$
  $ddl$;

  DROP TRIGGER trg_gl_loan_payments ON public.account_transactions;
  DROP TRIGGER trg_loan_emi_guard ON public.account_transactions;
  DROP TRIGGER trg_loan_emi_guard ON public.expenses;
  DROP TRIGGER trg_loan_delete_guard ON public.accounts;
  DROP FUNCTION public._loan_delete_guard();
  DROP FUNCTION public.gl_post_loan_payments();
  DROP FUNCTION public._loan_emi_guard();
  DROP FUNCTION public.pay_loan_emi(text, text, text, numeric, date, text);
  DROP FUNCTION public.reverse_loan_emi(text, text);
  DROP FUNCTION public.is_owner_or_daybook_editor();
  DROP TABLE public.loan_emi_reversals;

  v_def := pg_get_functiondef('public._restore_optional_tables()'::regprocedure);
  v_def := pg_temp.emi_unswap(v_def,
    E'  -- loan_emi_reversals: 20270220.\n'
    '  SELECT ARRAY[''client_refunds'', ''loan_emi_reversals'']::text[]\n',
    E'  SELECT ARRAY[''client_refunds'']::text[]\n',
    '_restore_optional_tables list');
  EXECUTE v_def;

  v_def := pg_get_functiondef('public.post_expense_to_ledger()'::regprocedure);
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

  DELETE FROM public.gl_accounts a WHERE a.code = '2300' AND a.name = 'Loans Payable'
     AND NOT EXISTS (SELECT 1 FROM public.gl_lines l WHERE l.account_id = a.id);
  DROP FUNCTION public.gl_loans_account(uuid);

  IF EXISTS (SELECT 1 FROM pg_proc WHERE pronamespace = 'public'::regnamespace
              AND prosrc LIKE '%20270220%' AND proname IN ('post_expense_to_ledger', 'gl_post_expenses', 'seed_tenant_chart_of_accounts',
                                                           '_restore_optional_tables')) THEN
    RAISE EXCEPTION 'undo 20270220: a body still carries 20270220';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_proc WHERE prosrc LIKE '%''2300'', ''Loans Payable''%' AND proname = 'seed_tenant_chart_of_accounts') THEN
    RAISE EXCEPTION 'undo 20270220: seed still adds 2300';
  END IF;
  IF 'loan_emi_reversals' = ANY (public._restore_optional_tables()) THEN
    RAISE EXCEPTION 'undo 20270220: _restore_optional_tables() still lists loan_emi_reversals';
  END IF;

  -- The helper lives in this session only; drop it so a second run works.
  DROP FUNCTION pg_temp.emi_unswap(text, text, text, text);
END
$undo$;
