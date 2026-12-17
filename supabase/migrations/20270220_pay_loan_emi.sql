-- ==============================================================
-- 20270220  Loan EMI: one server function, cash leaves once, the GL sees it
-- ==============================================================
-- Before: the web's payEMI wrote two rows straight from the browser:
--   * account_transactions LOAN_EMI OUT for the whole EMI (cash/bank book), and
--   * an Interest expense with payment_method = the EMI's mode, which
--     post_expense_to_ledger then paid AGAIN from a cash/bank account
--     (its own EXPENSE OUT row), and gl_post_expenses posted Dr 5200 / Cr 1000.
-- So the interest left cash twice, the GL only lost the interest from cash
-- (the EMI itself had no journal) and no liability ever went down.
--
-- After, for one EMI of A with interest I (principal A - I):
--   cash book   one OUT of A from the paying account        (LOAN_EMI row)
--   P&L         interest I, once                            (the expense)
--   GL          EMI journal       Dr 2300 Loans Payable A / Cr 1000 A
--               interest journal  Dr 5200 I               / Cr 2300 I
--               net: Cr 1000 A, Dr 5200 I, Dr 2300 (A - I) = the principal
-- Interest accrues on the loan and the EMI pays the loan, so each event
-- posts its own journal once and a later edit or delete of one re-posts only
-- that one (gl_drop_source_journal, as every other gl_post_*).
--
-- What this does
--   1. New account 2300 "Loans Payable" (LIABILITY, Non-Current Liabilities,
--      CREDIT) for every shop now; new shops from seed_tenant_chart_of_accounts;
--      gl_loans_account() creates it on first use for any shop still without.
--   2. pay_loan_emi(p_key, p_loan_id, p_from_account_id, p_amount, p_date,
--      p_mode): the server works out interest and principal (the same replay
--      as the web's loanStats), writes the LOAN_EMI row and the interest
--      expense in one transaction, marked payment_method 'LOAN_EMI'.
--      p_key makes it idempotent: the same key again returns the first
--      payment (replay: true) and writes nothing.
--   3. post_expense_to_ledger: a LOAN_EMI expense moves no cash (like
--      ADVANCE / ADJUSTMENT). Only pay_loan_emi may write one, and an
--      existing one cannot be switched to a cash/bank method (that would pay
--      the interest twice again).
--   4. gl_post_expenses: a LOAN_EMI expense credits 2300, not 1000.
--   5. New trigger trg_gl_loan_payments on account_transactions: a LOAN_EMI
--      row posts Dr 2300 / Cr 1000 (reference LOAN_EMI, the row id). Only
--      pay_loan_emi may write a NEW LOAN_EMI row (an old web build that still
--      inserts directly is refused with a clear message instead of paying the
--      interest twice). Stands aside during a shop restore.
--
-- What it does not touch
--   * Profit / COGS. Sales, purchases, returns, payroll journals.
--   * Past rows: no back-fill here. Old LOAN_EMI rows keep no journal and old
--     interest expenses keep their extra cash row until the owner runs the
--     separate repair (supabase/tests/pay_loan_emi_repair_demo.sql).
--   * The plan lock (20270210/20270217, on the lock line): it should open
--     pay_loan_emi by marker; see the PR.
--
-- Undo: supabase/tests/pay_loan_emi_undo.sql (refuses while rows made under
-- this rule exist, so no money posting is silently re-meant).
--
-- New functions only; changed functions keep their signatures (no overloads).

SET lock_timeout = '10s';

DO $pre$
BEGIN
  IF to_regprocedure('public.pay_loan_emi(text,text,text,numeric,date,text)') IS NOT NULL
     OR to_regprocedure('public.gl_loans_account(uuid)') IS NOT NULL
     OR to_regprocedure('public.gl_post_loan_payments()') IS NOT NULL THEN
    RAISE EXCEPTION '20270220: already applied (a function it creates exists)';
  END IF;
  IF EXISTS (SELECT 1 FROM public.gl_accounts WHERE code = '2300'
              AND (name <> 'Loans Payable' OR type::text <> 'LIABILITY')) THEN
    RAISE EXCEPTION '20270220: code 2300 is already used for another account';
  END IF;
  IF EXISTS (SELECT 1 FROM public.expenses WHERE upper(payment_method) = 'LOAN_EMI') THEN
    RAISE EXCEPTION '20270220: an expense already uses payment_method LOAN_EMI';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = 'trg_expenses_post_ledger' AND tgrelid = 'public.expenses'::regclass)
     OR NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = 'trg_gl_expenses' AND tgrelid = 'public.expenses'::regclass) THEN
    RAISE EXCEPTION '20270220: the expense triggers are not where expected';
  END IF;
END
$pre$;

CREATE FUNCTION pg_temp.emi_swap(p_src text, p_from text, p_to text, p_what text)
RETURNS text LANGUAGE plpgsql AS $$
DECLARE v_n int := (length(p_src) - length(replace(p_src, p_from, ''))) / length(p_from);
BEGIN
  IF v_n <> 1 THEN
    RAISE EXCEPTION '20270220: anchor "%" found % times', p_what, v_n;
  END IF;
  RETURN replace(p_src, p_from, p_to);
END $$;

-- ── 1. The account ──────────────────────────────────────────────────────────
INSERT INTO public.gl_accounts (tenant_id, code, name, type, category, normal_balance)
SELECT t.id, '2300', 'Loans Payable', 'LIABILITY', 'Non-Current Liabilities', 'CREDIT'
  FROM public.tenants t
ON CONFLICT (tenant_id, code) DO NOTHING;

CREATE FUNCTION public.gl_loans_account(p_tenant_id uuid)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
-- loans_payable_account (20270220)
DECLARE v_id uuid;
BEGIN
  v_id := public.gl_account_id(p_tenant_id, '2300');
  IF v_id IS NULL THEN
    INSERT INTO public.gl_accounts (tenant_id, code, name, type, category, normal_balance)
    VALUES (p_tenant_id, '2300', 'Loans Payable', 'LIABILITY', 'Non-Current Liabilities', 'CREDIT')
    ON CONFLICT (tenant_id, code) DO NOTHING;
    v_id := public.gl_account_id(p_tenant_id, '2300');
  END IF;
  RETURN v_id;
END
$function$;
REVOKE ALL ON FUNCTION public.gl_loans_account(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.gl_loans_account(uuid) TO service_role;

DO $seed$
DECLARE v_def text := pg_get_functiondef('public.seed_tenant_chart_of_accounts()'::regprocedure);
BEGIN
  v_def := pg_temp.emi_swap(v_def,
    E'        (NEW.id, ''2200'', ''Tax Payable (GST)'', ''LIABILITY'', ''Current Liabilities'', ''CREDIT''),\n',
    E'        (NEW.id, ''2200'', ''Tax Payable (GST)'', ''LIABILITY'', ''Current Liabilities'', ''CREDIT''),\n'
    '        (NEW.id, ''2300'', ''Loans Payable'', ''LIABILITY'', ''Non-Current Liabilities'', ''CREDIT''),\n',
    'seed 2200 row');
  EXECUTE v_def;
END
$seed$;

-- ── 2. Expenses: a LOAN_EMI interest moves no cash and credits 2300 ─────────
DO $exp$
DECLARE v_def text := pg_get_functiondef('public.post_expense_to_ledger()'::regprocedure);
BEGIN
  v_def := pg_temp.emi_swap(v_def,
    E'  IF TG_OP = ''UPDATE'' THEN\n    IF NEW.deleted_at IS NOT NULL THEN\n',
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
    '  END IF;\n\n'
    '  IF TG_OP = ''UPDATE'' THEN\n    IF NEW.deleted_at IS NOT NULL THEN\n',
    'post_expense_to_ledger UPDATE block');
  v_def := pg_temp.emi_swap(v_def,
    E'  IF v_method = ''ADJUSTMENT'' THEN RETURN NEW; END IF;\n',
    E'  IF v_method = ''ADJUSTMENT'' THEN RETURN NEW; END IF;\n'
    '  -- loan EMI interest (20270220): the cash left once, with the EMI.\n'
    '  IF v_method = ''LOAN_EMI'' THEN RETURN NEW; END IF;\n',
    'post_expense_to_ledger ADJUSTMENT skip');
  EXECUTE v_def;

  v_def := pg_get_functiondef('public.gl_post_expenses()'::regprocedure);
  v_def := pg_temp.emi_swap(v_def,
    E'      WHEN ''ADJUSTMENT'' THEN ''1200''\n',
    E'      WHEN ''ADJUSTMENT'' THEN ''1200''\n'
    '      -- loan EMI interest (20270220): accrues on the loan; the EMI pays it.\n'
    '      WHEN ''LOAN_EMI'' THEN ''2300''\n',
    'gl_post_expenses ADJUSTMENT credit');
  EXECUTE v_def;
END
$exp$;

-- ── 3. The EMI row's journal ────────────────────────────────────────────────
CREATE FUNCTION public.gl_post_loan_payments()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
-- loan_emi_journal (20270220)
DECLARE v_journal_id uuid;
BEGIN
  -- A restore puts back exactly what was saved. This trigger would
  -- re-post, re-derive or rewrite it, so it stands aside while one runs.
  IF public.is_restoring() THEN
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
  END IF;
  IF TG_OP = 'DELETE' THEN
    IF OLD.ref_type = 'LOAN_EMI' THEN
      PERFORM public.gl_drop_source_journal(OLD.tenant_id, 'LOAN_EMI', OLD.id);
    END IF;
    RETURN OLD;
  END IF;
  IF NEW.ref_type IS DISTINCT FROM 'LOAN_EMI' THEN
    IF TG_OP = 'UPDATE' AND OLD.ref_type = 'LOAN_EMI' THEN
      PERFORM public.gl_drop_source_journal(OLD.tenant_id, 'LOAN_EMI', OLD.id);
    END IF;
    RETURN NEW;
  END IF;
  -- Only pay_loan_emi writes a new loan payment: it books the interest with
  -- it. A direct insert (an old web build) would pay the interest twice.
  IF (TG_OP = 'INSERT' OR OLD.ref_type IS DISTINCT FROM 'LOAN_EMI')
     AND COALESCE(current_setting('app.loan_emi', true), '') <> 'on' THEN
    RAISE EXCEPTION USING MESSAGE = 'Loan payments are recorded with Pay EMI on the loan. Reload the app and try again.',
      HINT = 'LOAN_EMI_ONLY_BY_PAYMENT', ERRCODE = '42501';
  END IF;
  IF TG_OP = 'UPDATE' THEN
    PERFORM public.gl_drop_source_journal(OLD.tenant_id, 'LOAN_EMI', OLD.id);
  END IF;
  IF COALESCE(NEW.amount, 0) <= 0 OR NEW.direction IS DISTINCT FROM 'OUT' THEN
    RETURN NEW;
  END IF;
  INSERT INTO public.gl_journals (tenant_id, date, reference_type, reference_id, description)
  VALUES (NEW.tenant_id, NEW.date, 'LOAN_EMI', NEW.id, COALESCE(NEW.note, 'Loan payment'))
  RETURNING id INTO v_journal_id;
  INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, debit)
  VALUES (NEW.tenant_id, v_journal_id, public.gl_loans_account(NEW.tenant_id), NEW.amount);
  INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, credit)
  VALUES (NEW.tenant_id, v_journal_id, public.gl_account_id(NEW.tenant_id, '1000'), NEW.amount);
  RETURN NEW;
END
$function$;
REVOKE ALL ON FUNCTION public.gl_post_loan_payments() FROM PUBLIC, anon, authenticated;

CREATE TRIGGER trg_gl_loan_payments
AFTER INSERT OR UPDATE OR DELETE ON public.account_transactions
FOR EACH ROW EXECUTE FUNCTION public.gl_post_loan_payments();

-- ── 4. pay_loan_emi ─────────────────────────────────────────────────────────
CREATE FUNCTION public.pay_loan_emi(
  p_key text, p_loan_id text, p_from_account_id text,
  p_amount numeric DEFAULT NULL, p_date date DEFAULT NULL, p_mode text DEFAULT 'BANK')
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
-- pay_loan_emi (20270220)
DECLARE
  v_tenant uuid := public.current_tenant_id();
  v_txn_id text;
  v_exp_id text;
  v_old record;
  v_loan record;
  v_from record;
  v_rate numeric;
  v_n numeric;
  v_emi numeric;
  v_bal numeric;
  v_pay record;
  v_int numeric;
  v_prin numeric;
  v_out numeric;
  v_amt numeric;
  v_mode text := upper(COALESCE(NULLIF(btrim(p_mode), ''), 'BANK'));
BEGIN
  IF v_tenant IS NULL THEN
    RAISE EXCEPTION 'Access denied' USING ERRCODE = '42501';
  END IF;
  IF p_key IS NULL OR p_key !~ '^[A-Za-z0-9_-]{8,64}$' THEN
    RAISE EXCEPTION USING MESSAGE = 'The payment has no id. Close the screen and try again.', HINT = 'EMI_NO_KEY', ERRCODE = '22023';
  END IF;
  IF v_mode !~ '^[A-Z_]{1,20}$' OR v_mode = 'LOAN_EMI' THEN
    RAISE EXCEPTION USING MESSAGE = 'Pick how the EMI was paid.', HINT = 'EMI_MODE', ERRCODE = '22023';
  END IF;
  IF p_date IS NULL THEN
    RAISE EXCEPTION USING MESSAGE = 'Pick the date the EMI was paid.', HINT = 'EMI_DATE', ERRCODE = '22023';
  END IF;
  v_txn_id := 'ATX-EMI-' || p_key;
  v_exp_id := 'EXP-EMI-' || p_key;

  -- One payment per key, even when two tries arrive together.
  PERFORM pg_advisory_xact_lock(hashtext('pay_loan_emi'), hashtext(v_tenant::text || ':' || p_key));
  SELECT t.tenant_id, t.amount, t.ref_id, t.account_id INTO v_old
    FROM public.account_transactions t WHERE t.id = v_txn_id LIMIT 1;
  IF FOUND THEN
    IF v_old.tenant_id IS DISTINCT FROM v_tenant THEN
      RAISE EXCEPTION 'Access denied' USING ERRCODE = '42501';
    END IF;
    SELECT e.amount INTO v_int FROM public.expenses e
     WHERE e.id = v_exp_id AND e.tenant_id = v_tenant AND e.deleted_at IS NULL;
    v_int := COALESCE(v_int, 0);
    RETURN jsonb_build_object('ok', true, 'replay', true, 'transaction_id', v_txn_id,
      'expense_id', CASE WHEN v_int > 0 THEN v_exp_id END,
      'amount', v_old.amount, 'interest', v_int, 'principal', greatest(0, v_old.amount - v_int));
  END IF;

  SELECT * INTO v_loan FROM public.accounts
   WHERE id = p_loan_id AND tenant_id = v_tenant AND deleted_at IS NULL AND type = 'LOAN'
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING MESSAGE = 'That loan was not found in this shop.', HINT = 'EMI_LOAN_NOT_FOUND', ERRCODE = '22023';
  END IF;
  SELECT * INTO v_from FROM public.accounts
   WHERE id = p_from_account_id AND tenant_id = v_tenant AND deleted_at IS NULL AND type <> 'LOAN';
  IF NOT FOUND THEN
    RAISE EXCEPTION USING MESSAGE = 'Pick the cash or bank account the EMI was paid from.', HINT = 'EMI_FROM_ACCOUNT', ERRCODE = '22023';
  END IF;

  -- The web's loanStats (hooks/useAccounts.js), on the server: replay every
  -- payment so far, oldest first; interest each time on what was still owed.
  v_rate := COALESCE(v_loan.loan_rate, 0) / 12 / 100;
  v_n := COALESCE(v_loan.loan_tenure_months, 0);
  v_bal := COALESCE(v_loan.loan_principal, 0);
  v_emi := COALESCE(v_loan.loan_emi, 0);
  IF v_emi = 0 AND v_bal > 0 AND v_n > 0 THEN
    v_emi := CASE WHEN v_rate = 0 THEN round(v_bal / v_n)
                  ELSE round(v_bal * v_rate * power(1 + v_rate, v_n) / (power(1 + v_rate, v_n) - 1)) END;
  END IF;
  FOR v_pay IN
    SELECT t.amount FROM public.account_transactions t
     WHERE t.tenant_id = v_tenant AND t.ref_type = 'LOAN_EMI' AND t.ref_id = v_loan.id
     ORDER BY t.date, t.id
  LOOP
    v_int := round(v_bal * v_rate);
    v_prin := least(round(COALESCE(v_pay.amount, 0)) - v_int, round(v_bal));
    v_bal := v_bal - v_prin;
  END LOOP;
  v_out := greatest(0, round(v_bal));
  IF v_out <= 0 THEN
    RAISE EXCEPTION USING MESSAGE = 'This loan is already paid off.', HINT = 'EMI_LOAN_CLEARED', ERRCODE = '22023';
  END IF;
  v_int := round(v_out * v_rate);
  v_amt := least(round(COALESCE(NULLIF(p_amount, 0), v_emi)), v_out + v_int);
  IF v_amt IS NULL OR v_amt <= 0 THEN
    RAISE EXCEPTION USING MESSAGE = 'Enter an amount above zero.', HINT = 'EMI_AMOUNT', ERRCODE = '22023';
  END IF;
  v_prin := greatest(0, v_amt - v_int);

  PERFORM public.gl_loans_account(v_tenant);
  PERFORM set_config('app.loan_emi', 'on', true);
  INSERT INTO public.account_transactions
    (id, tenant_id, account_id, date, direction, amount, mode, ref_type, ref_id, note)
  VALUES (v_txn_id, v_tenant, v_from.id, p_date, 'OUT', v_amt, v_mode, 'LOAN_EMI', v_loan.id,
          format('Loan payment · %s (int ₹%s + prin ₹%s)', v_loan.name, v_int, v_prin));
  -- Interest is a finance cost on the P&L. It is booked in full even when the
  -- payment is smaller (the unpaid part is added to the loan, as loanStats
  -- does); its cash left with the EMI row above, never again.
  IF v_int > 0 THEN
    INSERT INTO public.expenses (id, tenant_id, note, amount, category, date, payment_method, created_at)
    VALUES (v_exp_id, v_tenant, 'Loan interest · ' || v_loan.name, v_int, 'Interest', p_date::text, 'LOAN_EMI', now());
  END IF;
  PERFORM set_config('app.loan_emi', '', true);

  RETURN jsonb_build_object('ok', true, 'replay', false, 'transaction_id', v_txn_id,
    'expense_id', CASE WHEN v_int > 0 THEN v_exp_id END,
    'amount', v_amt, 'interest', v_int, 'principal', v_prin,
    -- as loanStats: interest not covered by the payment is added to the loan
    'outstanding_after', greatest(0, v_out - (v_amt - v_int)));
END
$function$;
REVOKE ALL ON FUNCTION public.pay_loan_emi(text, text, text, numeric, date, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.pay_loan_emi(text, text, text, numeric, date, text) TO authenticated, service_role;

-- ── Self-check, in this transaction ─────────────────────────────────────────
DO $post$
DECLARE v_src text;
BEGIN
  SELECT prosrc INTO v_src FROM pg_proc WHERE oid = 'public.post_expense_to_ledger()'::regprocedure;
  IF position('LOAN_EMI_ONLY_BY_PAYMENT' IN v_src) = 0 OR position('IF v_method = ''LOAN_EMI'' THEN RETURN NEW; END IF;' IN v_src) = 0
     OR position('public.is_restoring()' IN v_src) = 0 THEN
    RAISE EXCEPTION '20270220 self-check: post_expense_to_ledger is not the new body';
  END IF;
  SELECT prosrc INTO v_src FROM pg_proc WHERE oid = 'public.gl_post_expenses()'::regprocedure;
  IF position('WHEN ''LOAN_EMI'' THEN ''2300''' IN v_src) = 0 OR position('public.is_restoring()' IN v_src) = 0 THEN
    RAISE EXCEPTION '20270220 self-check: gl_post_expenses is not the new body';
  END IF;
  SELECT prosrc INTO v_src FROM pg_proc WHERE oid = 'public.seed_tenant_chart_of_accounts()'::regprocedure;
  IF position('''2300'', ''Loans Payable''' IN v_src) = 0 THEN
    RAISE EXCEPTION '20270220 self-check: new shops would not get 2300';
  END IF;
  IF EXISTS (SELECT 1 FROM public.tenants t WHERE public.gl_account_id(t.id, '2300') IS NULL) THEN
    RAISE EXCEPTION '20270220 self-check: a shop has no 2300 account';
  END IF;
  IF (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace
       AND proname IN ('pay_loan_emi', 'gl_loans_account', 'gl_post_loan_payments', 'post_expense_to_ledger', 'gl_post_expenses', 'seed_tenant_chart_of_accounts')) <> 6 THEN
    RAISE EXCEPTION '20270220 self-check: an overload appeared';
  END IF;
  IF has_function_privilege('anon', 'public.pay_loan_emi(text,text,text,numeric,date,text)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.gl_loans_account(uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION '20270220 self-check: grants are wrong';
  END IF;
END
$post$;
