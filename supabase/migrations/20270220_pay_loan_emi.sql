-- ==============================================================
-- 20270220  Loan EMI: server functions, cash leaves once, the GL sees it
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
--
-- What this does
--   1. Account 2300 "Loans Payable" (LIABILITY, Non-Current Liabilities,
--      CREDIT) for every shop; new shops from seed_tenant_chart_of_accounts;
--      gl_loans_account() creates it on first use for any shop still without.
--   2. is_owner_or_daybook_editor(): an active login that is OWNER, platform
--      admin, or holds permissions.daybook.edit. Cash & Bank is gated on the
--      web's 'daybook' module (there is no 'accounts' module to grant).
--   3. pay_loan_emi(p_key, p_loan_id, p_from_account_id, p_amount, p_date,
--      p_mode): the server works out interest and principal (the web's
--      loanStats replay), writes the EMI row (id ATX-EMI-<key>) and the
--      interest expense (id EXP-EMI-<key>, payment_method LOAN_EMI) in one
--      transaction. Same key again = the first payment back, nothing written.
--      Refuses: no permission; a date before the loan's last EMI or more than
--      a day ahead; a mode other than CASH / BANK / UPI / CARD.
--   4. reverse_loan_emi(p_key, p_emi_id): same permission; undoes the loan's
--      LATEST EMI only (so the replay of the rest stays true): both rows and
--      both journals, in one transaction. Same key again = the first answer.
--      An undone payment's key can never pay again. Log: loan_emi_reversals
--      (no client access).
--   5. The two rows are read-only for clients (trigger trg_loan_emi_guard on
--      account_transactions and on expenses): no insert, update, delete or
--      soft delete of ANY loan payment row (ATX-EMI-*, and old-style LOAN_EMI
--      rows too: a date edit there could block the loan) or of a LOAN_EMI
--      interest expense, except inside the two functions, the repair script
--      (same marker) and a shop restore.
--      Only the canonical spelling LOAN_EMI is accepted (no 'loan_emi').
--      A shop restore is let through (tenants cannot be deleted while they
--      have rows: no cascade from tenants to these tables).
--   6. post_expense_to_ledger: a LOAN_EMI expense moves no cash.
--      gl_post_expenses: a LOAN_EMI expense credits 2300, not 1000.
--   7. trg_gl_loan_payments on account_transactions: an EMI row written by
--      pay_loan_emi (ATX-EMI-*) posts Dr 2300 / Cr 1000. Old-style rows are
--      NOT posted here; only the separate repair script handles them.
--   8. trg_loan_delete_guard on accounts: a LOAN account that has payment
--      rows cannot be deleted, hard or soft (deleted_at set: what the web and
--      the desktop queue do): "This loan has payments. Undo them first, or
--      keep the loan." Otherwise the loan card vanishes while its EMIs stay in
--      the books, and Undo can no longer be reached.
--   9. loan_emi_reversals is a shop table (tenant_id), so backups carry it.
--      It joins _restore_optional_tables(): a backup taken before this
--      migration restores as long as the shop has no reversal rows.
--
-- Checklist for any migration that adds a shop table (tenant_id):
--   [x] new columns nullable          [x] triggers stand aside on is_restoring()
--   [x] the table is in _restore_optional_tables(), or older backups are refused
--
-- What it does not touch
--   * Profit / COGS. Sales, purchases, returns, payroll journals.
--   * Past rows (see the repair script, owner's call).
--   * Loan drawdowns (an open question in the PR).
--   * The plan lock (lock line: opens by the two functions' marker).
--
-- Atomic: the whole migration is ONE statement (a single DO block), so the
-- pre-checks, every change and the self-check commit or fail together under
-- any runner (MCP apply_migration, supabase db query, psql). No BEGIN/COMMIT.
--
-- Second run: with everything in place it writes only pay_loan_emi again and
-- changes nothing else; with a part of it missing it refuses.
--
-- Undo: supabase/tests/pay_loan_emi_undo.sql (refuses while rows made under
-- this rule exist).
-- New functions only; changed functions keep their signatures (no overloads).

DO $mig$
DECLARE
  v_def text;
  v_src text;
  v_pay text;
BEGIN
  PERFORM set_config('lock_timeout', '10s', true);

  -- ── pay_loan_emi, the text (created in step 7) ────────────────────────────
  v_pay := $ddl$
    CREATE OR REPLACE FUNCTION public.pay_loan_emi(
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
      v_last date;
      v_today date := (now() AT TIME ZONE 'Asia/Kolkata')::date;
      v_mode text := upper(btrim(COALESCE(NULLIF(btrim(p_mode), ''), 'BANK')));
    BEGIN
      IF v_tenant IS NULL OR NOT public.is_owner_or_daybook_editor() THEN
        RAISE EXCEPTION USING MESSAGE = 'Only the owner, or a login allowed to edit the Day Book, can pay a loan EMI.',
          HINT = 'EMI_NOT_ALLOWED', ERRCODE = '42501';
      END IF;
      IF public.is_restoring() THEN
        RAISE EXCEPTION USING MESSAGE = 'A shop restore is running. Try again when it has finished.', HINT = 'EMI_RESTORING', ERRCODE = '55000';
      END IF;
      IF p_key IS NULL OR p_key !~ '^[A-Za-z0-9_-]{8,64}$' THEN
        RAISE EXCEPTION USING MESSAGE = 'The payment has no id. Close the screen and try again.', HINT = 'EMI_NO_KEY', ERRCODE = '22023';
      END IF;
      IF v_mode NOT IN ('CASH', 'BANK', 'UPI', 'CARD') THEN
        RAISE EXCEPTION USING MESSAGE = 'Pick how the EMI was paid: cash, bank, UPI or card.', HINT = 'EMI_MODE', ERRCODE = '22023';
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
      IF EXISTS (SELECT 1 FROM public.loan_emi_reversals r WHERE r.tenant_id = v_tenant AND r.emi_id = v_txn_id) THEN
        RAISE EXCEPTION USING MESSAGE = 'This payment was undone. Start a new payment to pay again.', HINT = 'EMI_UNDONE', ERRCODE = '22023';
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
      SELECT max(t.date) INTO v_last FROM public.account_transactions t
       WHERE t.tenant_id = v_tenant AND t.ref_type = 'LOAN_EMI' AND t.ref_id = v_loan.id;
      IF v_last IS NOT NULL AND p_date < v_last THEN
        RAISE EXCEPTION USING MESSAGE = format('The EMI date cannot be before this loan''s last EMI (%s).', to_char(v_last, 'DD Mon YYYY')),
          HINT = 'EMI_DATE_BEFORE_LAST', ERRCODE = '22023';
      END IF;
      IF p_date > v_today + 1 THEN
        RAISE EXCEPTION USING MESSAGE = 'The EMI date cannot be more than one day ahead.', HINT = 'EMI_DATE_FUTURE', ERRCODE = '22023';
      END IF;

      -- The web's loanStats (hooks/useAccounts.js), on the server: replay every
      -- payment so far, oldest first; interest each time on what was still owed.
      -- Interest multiplies first and divides once (the web's monthInterest):
      -- 13 / 12 is cut short, so 75,000 at 13% (812.50) came to 812, not 813.
      -- v_rate is for the instalment only.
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
         ORDER BY t.date, t.created_at, t.id
      LOOP
        v_int := round(v_bal * COALESCE(v_loan.loan_rate, 0) / 1200);
        v_prin := least(round(COALESCE(v_pay.amount, 0)) - v_int, round(v_bal));
        v_bal := v_bal - v_prin;
      END LOOP;
      v_out := greatest(0, round(v_bal));
      IF v_out <= 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'This loan is already paid off.', HINT = 'EMI_LOAN_CLEARED', ERRCODE = '22023';
      END IF;
      v_int := round(v_out * COALESCE(v_loan.loan_rate, 0) / 1200);
      v_amt := least(round(COALESCE(NULLIF(p_amount, 0), v_emi)), v_out + v_int);
      IF v_amt IS NULL OR v_amt <= 0 THEN
        RAISE EXCEPTION USING MESSAGE = 'Enter an amount above zero.', HINT = 'EMI_AMOUNT', ERRCODE = '22023';
      END IF;
      v_prin := greatest(0, v_amt - v_int);

      PERFORM public.gl_loans_account(v_tenant);
      PERFORM set_config('app.loan_emi', 'on', true);
      INSERT INTO public.account_transactions
        (id, tenant_id, account_id, date, direction, amount, mode, ref_type, ref_id, note, created_at)
      VALUES (v_txn_id, v_tenant, v_from.id, p_date, 'OUT', v_amt, v_mode, 'LOAN_EMI', v_loan.id,
              format('Loan payment · %s (int ₹%s + prin ₹%s)', v_loan.name, v_int, v_prin), clock_timestamp());
      -- Interest is a finance cost on the P&L, booked in full even when the
      -- payment is smaller (the unpaid part is added to the loan, as loanStats
      -- does); its cash left with the EMI row above, never again.
      IF v_int > 0 THEN
        INSERT INTO public.expenses (id, tenant_id, note, amount, category, date, payment_method, created_at)
        VALUES (v_exp_id, v_tenant, 'Loan interest · ' || v_loan.name, v_int, 'Interest', p_date::text, 'LOAN_EMI', clock_timestamp());
      END IF;
      PERFORM set_config('app.loan_emi', '', true);

      RETURN jsonb_build_object('ok', true, 'replay', false, 'transaction_id', v_txn_id,
        'expense_id', CASE WHEN v_int > 0 THEN v_exp_id END,
        'amount', v_amt, 'interest', v_int, 'principal', v_prin,
        -- as loanStats: interest not covered by the payment is added to the loan
        'outstanding_after', greatest(0, v_out - (v_amt - v_int)));
    END
    $function$
  $ddl$;

  -- Everything is here already: only pay_loan_emi is written again, in place
  -- (same signature, grants kept). For DEV, which may hold the first version of
  -- it, whose interest was Rs 1 low when it was exactly on 50 paise.
  IF to_regprocedure('public.pay_loan_emi(text,text,text,numeric,date,text)') IS NOT NULL
     AND to_regprocedure('public.reverse_loan_emi(text,text)') IS NOT NULL
     AND to_regprocedure('public.gl_loans_account(uuid)') IS NOT NULL
     AND to_regprocedure('public.is_owner_or_daybook_editor()') IS NOT NULL
     AND to_regprocedure('public._loan_delete_guard()') IS NOT NULL
     AND to_regprocedure('public.gl_post_loan_payments()') IS NOT NULL
     AND to_regprocedure('public._loan_emi_guard()') IS NOT NULL
     AND to_regclass('public.loan_emi_reversals') IS NOT NULL THEN
    EXECUTE v_pay;
    RAISE NOTICE '20270220: already applied; only pay_loan_emi was written again';
    RETURN;
  END IF;

  -- ── Pre-checks ────────────────────────────────────────────────────────────
  IF to_regprocedure('public.pay_loan_emi(text,text,text,numeric,date,text)') IS NOT NULL
     OR to_regprocedure('public.reverse_loan_emi(text,text)') IS NOT NULL
     OR to_regprocedure('public.gl_loans_account(uuid)') IS NOT NULL
     OR to_regprocedure('public.is_owner_or_daybook_editor()') IS NOT NULL
     OR to_regprocedure('public._loan_delete_guard()') IS NOT NULL
     OR to_regprocedure('public.gl_post_loan_payments()') IS NOT NULL
     OR to_regprocedure('public._loan_emi_guard()') IS NOT NULL
     OR to_regclass('public.loan_emi_reversals') IS NOT NULL THEN
    RAISE EXCEPTION '20270220: applied in part (something it creates exists, something is missing)';
  END IF;
  IF EXISTS (SELECT 1 FROM public.gl_accounts WHERE code = '2300'
              AND (name <> 'Loans Payable' OR type::text <> 'LIABILITY')) THEN
    RAISE EXCEPTION '20270220: code 2300 is already used for another account';
  END IF;
  IF EXISTS (SELECT 1 FROM public.expenses WHERE upper(btrim(payment_method)) = 'LOAN_EMI') THEN
    RAISE EXCEPTION '20270220: an expense already uses payment_method LOAN_EMI';
  END IF;
  IF EXISTS (SELECT 1 FROM public.account_transactions
              WHERE upper(btrim(ref_type)) = 'LOAN_EMI' AND ref_type <> 'LOAN_EMI') THEN
    RAISE EXCEPTION '20270220: a loan payment row uses a non-canonical ref_type spelling; fix it first';
  END IF;
  IF EXISTS (SELECT 1 FROM public.account_transactions WHERE id LIKE 'ATX-EMI-%')
     OR EXISTS (SELECT 1 FROM public.expenses WHERE id LIKE 'EXP-EMI-%') THEN
    RAISE EXCEPTION '20270220: ids ATX-EMI-* / EXP-EMI-* are already in use';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = 'trg_expenses_post_ledger' AND tgrelid = 'public.expenses'::regclass)
     OR NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = 'trg_gl_expenses' AND tgrelid = 'public.expenses'::regclass) THEN
    RAISE EXCEPTION '20270220: the expense triggers are not where expected';
  END IF;
  IF to_regprocedure('public._restore_optional_tables()') IS NULL THEN
    RAISE EXCEPTION '20270220: _restore_optional_tables() (20270186) is missing';
  END IF;

  EXECUTE $ddl$
    CREATE FUNCTION pg_temp.emi_swap(p_src text, p_from text, p_to text, p_what text)
    RETURNS text LANGUAGE plpgsql AS $f$
    DECLARE v_n int := (length(p_src) - length(replace(p_src, p_from, ''))) / length(p_from);
    BEGIN
      IF v_n <> 1 THEN
        RAISE EXCEPTION '20270220: anchor "%" found % times', p_what, v_n;
      END IF;
      RETURN replace(p_src, p_from, p_to);
    END $f$
  $ddl$;

  -- ── 1. The account ────────────────────────────────────────────────────────
  INSERT INTO public.gl_accounts (tenant_id, code, name, type, category, normal_balance)
  SELECT t.id, '2300', 'Loans Payable', 'LIABILITY', 'Non-Current Liabilities', 'CREDIT'
    FROM public.tenants t
  ON CONFLICT (tenant_id, code) DO NOTHING;

  EXECUTE $ddl$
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
    $function$
  $ddl$;
  REVOKE ALL ON FUNCTION public.gl_loans_account(uuid) FROM PUBLIC, anon, authenticated;
  GRANT EXECUTE ON FUNCTION public.gl_loans_account(uuid) TO service_role;

  v_def := pg_get_functiondef('public.seed_tenant_chart_of_accounts()'::regprocedure);
  v_def := pg_temp.emi_swap(v_def,
    E'        (NEW.id, ''2200'', ''Tax Payable (GST)'', ''LIABILITY'', ''Current Liabilities'', ''CREDIT''),\n',
    E'        (NEW.id, ''2200'', ''Tax Payable (GST)'', ''LIABILITY'', ''Current Liabilities'', ''CREDIT''),\n'
    '        (NEW.id, ''2300'', ''Loans Payable'', ''LIABILITY'', ''Non-Current Liabilities'', ''CREDIT''),\n',
    'seed 2200 row');
  EXECUTE v_def;

  -- ── 2. Who may pay or undo an EMI ─────────────────────────────────────────
  EXECUTE $ddl$
    CREATE FUNCTION public.is_owner_or_daybook_editor()
    RETURNS boolean
    LANGUAGE sql
    STABLE
    SECURITY DEFINER
    SET search_path TO 'public'
    AS $function$
      -- owner or daybook editor (20270220): who may pay or undo a loan EMI.
      -- Active login; OWNER or platform admin; or a login whose stored
      -- permissions say daybook.edit (Cash & Bank is the web's daybook module).
      -- The web shows Pay EMI / Undo by the same rule (lib/loanEmiAccess.js).
      SELECT EXISTS (
        SELECT 1 FROM public.users u
         WHERE u.id = (auth.uid())::text AND u.deleted_at IS NULL
           AND upper(regexp_replace(coalesce(u.status, ''), '\s', '', 'g')) <> 'INACTIVE'
           AND (
             u.roles && ARRAY['OWNER', 'GLOBAL_ADMIN']::text[]
             OR coalesce(u.permissions -> 'daybook' ->> 'edit', '') = 'true'
           )
      );
    $function$
  $ddl$;
  REVOKE ALL ON FUNCTION public.is_owner_or_daybook_editor() FROM PUBLIC, anon;
  GRANT EXECUTE ON FUNCTION public.is_owner_or_daybook_editor() TO authenticated, service_role;

  -- ── 3. Undo log ───────────────────────────────────────────────────────────
  CREATE TABLE public.loan_emi_reversals (
    tenant_id   uuid NOT NULL REFERENCES public.tenants(id) ON DELETE CASCADE,
    key         text NOT NULL,
    emi_id      text NOT NULL,
    loan_id     text NOT NULL,
    amount      numeric NOT NULL,
    interest    numeric NOT NULL,
    emi_date    date NOT NULL,
    reversed_by text,
    reversed_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (tenant_id, key),
    UNIQUE (tenant_id, emi_id)
  );
  ALTER TABLE public.loan_emi_reversals ENABLE ROW LEVEL SECURITY;
  REVOKE ALL ON public.loan_emi_reversals FROM PUBLIC, anon, authenticated;

  -- A shop table: backups carry it. Backups taken before today lack it, so
  -- it is optional on restore (exactly as 20270186 did for client_refunds).
  v_def := pg_get_functiondef('public._restore_optional_tables()'::regprocedure);
  v_def := pg_temp.emi_swap(v_def,
    E'  -- client_refunds: 20270186.\n  SELECT ARRAY[''client_refunds'']::text[]\n',
    E'  -- client_refunds: 20270186.\n'
    '  -- loan_emi_reversals: 20270220.\n'
    '  SELECT ARRAY[''client_refunds'', ''loan_emi_reversals'']::text[]\n',
    '_restore_optional_tables list');
  EXECUTE v_def;

  -- ── 4. Expenses: a LOAN_EMI interest moves no cash and credits 2300 ───────
  v_def := pg_get_functiondef('public.post_expense_to_ledger()'::regprocedure);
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

  -- ── 5. Read-only rows ─────────────────────────────────────────────────────
  EXECUTE $ddl$
    CREATE FUNCTION public._loan_emi_guard()
    RETURNS trigger
    LANGUAGE plpgsql
    SECURITY DEFINER
    SET search_path TO 'public'
    AS $function$
    -- loan_emi_guard (20270220): EMI rows and their interest are written,
    -- and undone, only by pay_loan_emi / reverse_loan_emi.
    DECLARE
      v_old_locked boolean := false;
      v_new_emi    boolean := false;
      v_kind       boolean := false;
      v_spelling   text;
    BEGIN
      -- A restore puts back exactly what was saved; the two functions set the marker.
      IF public.is_restoring() OR COALESCE(current_setting('app.loan_emi', true), '') = 'on' THEN
        IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
        RETURN NEW;
      END IF;

      IF TG_TABLE_NAME = 'account_transactions' THEN
        IF TG_OP <> 'DELETE' THEN
          v_spelling := NEW.ref_type;
          v_kind := upper(btrim(COALESCE(NEW.ref_type, ''))) = 'LOAN_EMI';
          -- new: an insert, a row turned into a loan payment, or an id moved
          -- into ATX-EMI-*.
          v_new_emi := (TG_OP = 'INSERT' AND (v_kind OR NEW.id LIKE 'ATX-EMI-%'))
                    OR (TG_OP = 'UPDATE' AND (
                          (v_kind AND (OLD.ref_type IS DISTINCT FROM 'LOAN_EMI' OR NEW.ref_type <> 'LOAN_EMI'))
                       OR (NEW.id LIKE 'ATX-EMI-%' AND OLD.id IS DISTINCT FROM NEW.id)));
        END IF;
        IF TG_OP <> 'INSERT' THEN
          -- Every loan payment, old-style ones too: moving one's date or amount
          -- changes the loan's replay and can block its next EMI.
          v_old_locked := upper(btrim(COALESCE(OLD.ref_type, ''))) = 'LOAN_EMI';
        END IF;
      ELSE  -- expenses
        IF TG_OP <> 'DELETE' THEN
          v_spelling := NEW.payment_method;
          v_kind := upper(btrim(COALESCE(NEW.payment_method, ''))) = 'LOAN_EMI';
          v_new_emi := v_kind
                    OR (NEW.id LIKE 'EXP-EMI-%' AND (TG_OP = 'INSERT' OR OLD.id IS DISTINCT FROM NEW.id));
        END IF;
        IF TG_OP <> 'INSERT' THEN
          v_old_locked := upper(btrim(COALESCE(OLD.payment_method, ''))) = 'LOAN_EMI';
        END IF;
      END IF;

      IF v_old_locked THEN
        RAISE EXCEPTION USING
          MESSAGE = 'This loan payment cannot be changed or deleted here. Use "Undo this payment" on the loan (latest EMI only).',
          HINT = 'LOAN_EMI_READ_ONLY', ERRCODE = '42501';
      END IF;
      IF v_kind AND v_spelling <> 'LOAN_EMI' THEN
        RAISE EXCEPTION USING MESSAGE = 'Write LOAN_EMI exactly (capitals, no spaces).',
          HINT = 'LOAN_EMI_SPELLING', ERRCODE = '22023';
      END IF;
      IF v_new_emi THEN
        RAISE EXCEPTION USING
          MESSAGE = 'Loan payments and their interest are recorded with Pay EMI on the loan. Reload the app and try again.',
          HINT = 'LOAN_EMI_ONLY_BY_PAYMENT', ERRCODE = '42501';
      END IF;
      IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
      RETURN NEW;
    END
    $function$
  $ddl$;
  REVOKE ALL ON FUNCTION public._loan_emi_guard() FROM PUBLIC, anon, authenticated;
  CREATE TRIGGER trg_loan_emi_guard
    BEFORE INSERT OR UPDATE OR DELETE ON public.account_transactions
    FOR EACH ROW EXECUTE FUNCTION public._loan_emi_guard();
  CREATE TRIGGER trg_loan_emi_guard
    BEFORE INSERT OR UPDATE OR DELETE ON public.expenses
    FOR EACH ROW EXECUTE FUNCTION public._loan_emi_guard();

  -- ── 6. The EMI row's journal ──────────────────────────────────────────────
  EXECUTE $ddl$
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
      -- A gone or changed EMI row takes its journal with it (the guard lets
      -- that happen only inside pay/reverse_loan_emi, or for an old row).
      IF TG_OP IN ('UPDATE', 'DELETE') AND OLD.ref_type = 'LOAN_EMI' THEN
        PERFORM public.gl_drop_source_journal(OLD.tenant_id, 'LOAN_EMI', OLD.id);
      END IF;
      IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
      -- Posts only rows pay_loan_emi wrote. Old-style rows: the repair script.
      IF NEW.ref_type IS DISTINCT FROM 'LOAN_EMI' OR NEW.id NOT LIKE 'ATX-EMI-%'
         OR COALESCE(NEW.amount, 0) <= 0 OR NEW.direction IS DISTINCT FROM 'OUT' THEN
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
    $function$
  $ddl$;
  REVOKE ALL ON FUNCTION public.gl_post_loan_payments() FROM PUBLIC, anon, authenticated;
  CREATE TRIGGER trg_gl_loan_payments
    AFTER INSERT OR UPDATE OR DELETE ON public.account_transactions
    FOR EACH ROW EXECUTE FUNCTION public.gl_post_loan_payments();

  -- ── 6b. A loan with payments is not deleted (hard or soft) ───────────────
  EXECUTE $ddl$
    CREATE FUNCTION public._loan_delete_guard()
    RETURNS trigger
    LANGUAGE plpgsql
    SECURITY DEFINER
    SET search_path TO 'public'
    AS $function$
    -- loan_delete_guard (20270220): the payments would point at nothing, and
    -- a soft-deleted loan leaves the list, taking its Undo with it.
    BEGIN
      IF public.is_restoring() THEN
        IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
        RETURN NEW;
      END IF;
      -- UPDATE: only the moment it is soft-deleted (deleted_at NULL -> set).
      IF TG_OP = 'UPDATE' AND NOT (OLD.deleted_at IS NULL AND NEW.deleted_at IS NOT NULL) THEN
        RETURN NEW;
      END IF;
      IF OLD.type = 'LOAN' AND EXISTS (
           SELECT 1 FROM public.account_transactions t
            WHERE t.tenant_id = OLD.tenant_id AND t.ref_id = OLD.id
              AND upper(btrim(COALESCE(t.ref_type, ''))) = 'LOAN_EMI') THEN
        RAISE EXCEPTION USING MESSAGE = 'This loan has payments. Undo them first, or keep the loan.',
          HINT = 'LOAN_HAS_PAYMENTS', ERRCODE = '42501';
      END IF;
      IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
      RETURN NEW;
    END
    $function$
  $ddl$;
  REVOKE ALL ON FUNCTION public._loan_delete_guard() FROM PUBLIC, anon, authenticated;
  CREATE TRIGGER trg_loan_delete_guard
    BEFORE DELETE OR UPDATE OF deleted_at ON public.accounts
    FOR EACH ROW EXECUTE FUNCTION public._loan_delete_guard();

  -- ── 7. pay_loan_emi ───────────────────────────────────────────────────────
  EXECUTE v_pay;
  REVOKE ALL ON FUNCTION public.pay_loan_emi(text, text, text, numeric, date, text) FROM PUBLIC, anon;
  GRANT EXECUTE ON FUNCTION public.pay_loan_emi(text, text, text, numeric, date, text) TO authenticated, service_role;

  -- ── 8. reverse_loan_emi ───────────────────────────────────────────────────
  EXECUTE $ddl$
    CREATE FUNCTION public.reverse_loan_emi(p_key text, p_emi_id text)
    RETURNS jsonb
    LANGUAGE plpgsql
    SECURITY DEFINER
    SET search_path TO 'public'
    AS $function$
    -- reverse_loan_emi (20270220)
    DECLARE
      v_tenant uuid := public.current_tenant_id();
      v_done   record;
      v_row    record;
      v_latest text;
      v_int    numeric;
      v_exp_id text;
    BEGIN
      IF v_tenant IS NULL OR NOT public.is_owner_or_daybook_editor() THEN
        RAISE EXCEPTION USING MESSAGE = 'Only the owner, or a login allowed to edit the Day Book, can undo a loan EMI.',
          HINT = 'EMI_NOT_ALLOWED', ERRCODE = '42501';
      END IF;
      IF public.is_restoring() THEN
        RAISE EXCEPTION USING MESSAGE = 'A shop restore is running. Try again when it has finished.', HINT = 'EMI_RESTORING', ERRCODE = '55000';
      END IF;
      IF p_key IS NULL OR p_key !~ '^[A-Za-z0-9_-]{8,64}$' THEN
        RAISE EXCEPTION USING MESSAGE = 'The undo has no id. Close the screen and try again.', HINT = 'EMI_NO_KEY', ERRCODE = '22023';
      END IF;

      PERFORM pg_advisory_xact_lock(hashtext('reverse_loan_emi'), hashtext(v_tenant::text || ':' || COALESCE(p_emi_id, '')));
      -- Same key again, or this EMI already undone: the first answer.
      SELECT * INTO v_done FROM public.loan_emi_reversals r
       WHERE r.tenant_id = v_tenant AND (r.key = p_key OR r.emi_id = p_emi_id)
       ORDER BY (r.key = p_key) DESC LIMIT 1;
      IF FOUND THEN
        IF v_done.emi_id IS DISTINCT FROM p_emi_id THEN
          RAISE EXCEPTION USING MESSAGE = 'This undo id was already used for another payment. Close the screen and try again.',
            HINT = 'EMI_KEY_REUSED', ERRCODE = '22023';
        END IF;
        RETURN jsonb_build_object('ok', true, 'replay', true, 'emi_id', v_done.emi_id,
          'amount', v_done.amount, 'interest', v_done.interest);
      END IF;

      SELECT * INTO v_row FROM public.account_transactions t
       WHERE t.id = p_emi_id AND t.tenant_id = v_tenant AND t.ref_type = 'LOAN_EMI';
      IF NOT FOUND OR p_emi_id NOT LIKE 'ATX-EMI-%' THEN
        RAISE EXCEPTION USING MESSAGE = 'That loan payment was not found, or was recorded before Pay EMI moved to the server.',
          HINT = 'EMI_NOT_FOUND', ERRCODE = '22023';
      END IF;
      PERFORM 1 FROM public.accounts a WHERE a.id = v_row.ref_id AND a.tenant_id = v_tenant FOR UPDATE;
      SELECT t.id INTO v_latest FROM public.account_transactions t
       WHERE t.tenant_id = v_tenant AND t.ref_type = 'LOAN_EMI' AND t.ref_id = v_row.ref_id
       ORDER BY t.date DESC, t.created_at DESC, t.id DESC LIMIT 1;
      IF v_latest IS DISTINCT FROM p_emi_id THEN
        RAISE EXCEPTION USING MESSAGE = 'Only the latest EMI on a loan can be undone. Undo the later ones first.',
          HINT = 'EMI_NOT_LATEST', ERRCODE = '22023';
      END IF;

      v_exp_id := 'EXP-EMI-' || substr(p_emi_id, length('ATX-EMI-') + 1);
      SELECT e.amount INTO v_int FROM public.expenses e
       WHERE e.id = v_exp_id AND e.tenant_id = v_tenant AND e.deleted_at IS NULL;
      PERFORM set_config('app.loan_emi', 'on', true);
      -- The interest (soft-deleted: its journal goes; no cash row ever existed)
      DELETE FROM public.expenses WHERE id = v_exp_id AND tenant_id = v_tenant;
      -- The EMI row (its journal goes with it, trg_gl_loan_payments)
      DELETE FROM public.account_transactions WHERE id = p_emi_id AND tenant_id = v_tenant;
      PERFORM set_config('app.loan_emi', '', true);
      INSERT INTO public.loan_emi_reversals (tenant_id, key, emi_id, loan_id, amount, interest, emi_date, reversed_by)
      VALUES (v_tenant, p_key, p_emi_id, v_row.ref_id, v_row.amount, COALESCE(v_int, 0), v_row.date, (auth.uid())::text);

      RETURN jsonb_build_object('ok', true, 'replay', false, 'emi_id', p_emi_id,
        'amount', v_row.amount, 'interest', COALESCE(v_int, 0));
    END
    $function$
  $ddl$;
  REVOKE ALL ON FUNCTION public.reverse_loan_emi(text, text) FROM PUBLIC, anon;
  GRANT EXECUTE ON FUNCTION public.reverse_loan_emi(text, text) TO authenticated, service_role;

  -- ── Self-check, in this same statement ───────────────────────────────────
  SELECT prosrc INTO v_src FROM pg_proc WHERE oid = 'public.post_expense_to_ledger()'::regprocedure;
  IF position('IF v_method = ''LOAN_EMI'' THEN RETURN NEW; END IF;' IN v_src) = 0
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
       AND proname IN ('pay_loan_emi', 'reverse_loan_emi', 'is_owner_or_daybook_editor', 'gl_loans_account', 'gl_post_loan_payments',
                       '_loan_emi_guard', '_loan_delete_guard', 'post_expense_to_ledger', 'gl_post_expenses',
                       'seed_tenant_chart_of_accounts', '_restore_optional_tables')) <> 11 THEN
    RAISE EXCEPTION '20270220 self-check: an overload appeared';
  END IF;
  IF (SELECT count(*) FROM pg_trigger WHERE tgname = 'trg_loan_emi_guard'
       AND tgrelid IN ('public.account_transactions'::regclass, 'public.expenses'::regclass)) <> 2 THEN
    RAISE EXCEPTION '20270220 self-check: the guard is not on both tables';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = 'trg_loan_delete_guard' AND tgrelid = 'public.accounts'::regclass) THEN
    RAISE EXCEPTION '20270220 self-check: the loan delete guard is missing';
  END IF;
  IF NOT ('loan_emi_reversals' = ANY (public._restore_optional_tables()))
     OR NOT ('client_refunds' = ANY (public._restore_optional_tables())) THEN
    RAISE EXCEPTION '20270220 self-check: _restore_optional_tables() is not the new list';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.shop_backup_tables() b WHERE b.table_name = 'loan_emi_reversals') THEN
    RAISE EXCEPTION '20270220 self-check: backups would not carry loan_emi_reversals';
  END IF;
  IF has_function_privilege('anon', 'public.pay_loan_emi(text,text,text,numeric,date,text)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.reverse_loan_emi(text,text)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.gl_loans_account(uuid)', 'EXECUTE')
     OR has_table_privilege('authenticated', 'public.loan_emi_reversals', 'SELECT') THEN
    RAISE EXCEPTION '20270220 self-check: grants are wrong';
  END IF;

  -- The helper lives in this session only; drop it so the session stays clean.
  DROP FUNCTION pg_temp.emi_swap(text, text, text, text);
END
$mig$;
