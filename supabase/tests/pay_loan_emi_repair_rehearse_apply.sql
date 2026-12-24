BEGIN;
-- The shape, dates and amounts of the read-only listing of 24 Dec: 3 EMIs whose note names no
-- interest, each with an interest expense that has no cash row; 1 pair paid once; 2 EMIs with interest
-- in the note and no expense; 1 EMI whose interest was paid twice.
DO $setup$
DECLARE t uuid := '3d666d92-f5b4-44c3-a811-270557ad2fc6'; u uuid := gen_random_uuid();
BEGIN
  INSERT INTO public.tenants (id, name, slug, plan, status, plan_paid_until) VALUES (t, 'rehearsal', 'rehearsal-emi', 'PRO', 'ACTIVE', now() + interval '60 days');
  PERFORM set_config('app.restoring', 'on', true);
  INSERT INTO public.users (id, name, tenant_id, roles, status) VALUES (u::text, 'o', t, ARRAY['OWNER'], 'ACTIVE');
  INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance, is_default) VALUES ('RB-BANK', t, 'Bank', 'BANK', 1000000, true);
  INSERT INTO public.accounts (id, tenant_id, name, type, loan_principal, loan_rate, loan_tenure_months, loan_emi) VALUES ('RB-LOAN', t, 'Shop loan', 'LOAN', 500000, 12, 36, 16607);
  INSERT INTO public.account_transactions (id, tenant_id, account_id, date, direction, amount, mode, ref_type, ref_id, note, created_at, updated_at)
  SELECT v.id, t, 'RB-BANK', v.d, 'OUT', v.amount, 'BANK', 'LOAN_EMI', 'RB-LOAN', v.note, v.c, v.c FROM (VALUES
    ('RB-EMI-1', DATE '2026-04-25', 16607, 'EMI · Shop loan', TIMESTAMPTZ '2026-04-25 00:00+00'),
    ('RB-EMI-2', DATE '2026-05-25', 16607, 'EMI · Shop loan', TIMESTAMPTZ '2026-05-25 00:00+00'),
    ('RB-EMI-3', DATE '2026-06-24', 16607, 'EMI · Shop loan', TIMESTAMPTZ '2026-06-24 00:00+00'),
    ('RB-EMI-4', DATE '2026-06-25', 16607, 'EMI · Shop loan (int ₹4648 + prin ₹11959)', TIMESTAMPTZ '2026-06-25 02:07:42+00'),
    ('RB-EMI-5', DATE '2026-06-25', 5000, 'Loan payment · Shop loan (int ₹4529 + prin ₹471)', TIMESTAMPTZ '2026-06-25 02:29:18+00'),
    ('RB-EMI-6', DATE '2026-06-25', 200000, 'Loan payment · Shop loan (int ₹4524 + prin ₹195476)', TIMESTAMPTZ '2026-06-25 02:33:21+00'),
    ('RB-EMI-7', DATE '2026-12-12', 16607, 'Loan payment · Shop loan (int ₹2569 + prin ₹14038)', TIMESTAMPTZ '2026-12-12 01:31:47+00')) v(id, d, amount, note, c);
  -- put in without the triggers: no cash row, no journal
  INSERT INTO public.expenses (id, tenant_id, note, amount, category, date, payment_method, created_at, updated_at)
  SELECT v.id, t, 'Loan interest · Shop loan', v.amount, 'Interest', v.d, 'BANK', v.d::timestamptz, TIMESTAMPTZ '2026-06-26 00:00+00' FROM (VALUES
    ('RB-INT-1', 5000, '2026-04-25'), ('RB-INT-2', 4884, '2026-05-25'), ('RB-INT-3', 4767, '2026-06-24'), ('RB-INT-4', 4648, '2026-06-25')) v(id, amount, d);
  PERFORM set_config('app.restoring', '', true);
  -- the old web app's second write: the triggers give it a cash row and a journal
  INSERT INTO public.expenses (id, tenant_id, note, amount, category, date, payment_method, created_at, updated_at)
  VALUES ('RB-INT-7', t, 'Loan interest · Shop loan', 2569, 'Interest', '2026-12-12', 'BANK', TIMESTAMPTZ '2026-12-12 01:31:47.9+00', TIMESTAMPTZ '2026-12-12 01:31:48+00');
  -- a look-alike on a day with no EMI: it has a cash row and must not pair
  INSERT INTO public.expenses (id, tenant_id, note, amount, category, date, payment_method, created_at, updated_at)
  VALUES ('RB-DECOY', t, 'Loan interest · Shop loan', 2569, 'Interest', '2026-12-05', 'BANK', TIMESTAMPTZ '2026-12-05 10:00+05:30', TIMESTAMPTZ '2026-12-05 10:00+05:30');
END $setup$;

CREATE TEMP TABLE fp0 AS
  SELECT 'atx' k, id || '/' || ref_type || '/' || amount::text || '/' || COALESCE(updated_at::text, '') s FROM public.account_transactions WHERE tenant_id = '3d666d92-f5b4-44c3-a811-270557ad2fc6'
  UNION ALL SELECT 'exp', id || '/' || payment_method || '/' || amount::text || '/' || COALESCE(updated_at::text, '') || '/' || COALESCE(deleted_at::text, '') FROM public.expenses WHERE tenant_id = '3d666d92-f5b4-44c3-a811-270557ad2fc6'
  UNION ALL SELECT 'glj', id::text || '/' || reference_type || '/' || reference_id FROM public.gl_journals WHERE tenant_id = '3d666d92-f5b4-44c3-a811-270557ad2fc6'
  UNION ALL SELECT 'gll', l.journal_id::text || '/' || a.code || '/' || l.debit::text || '/' || l.credit::text FROM public.gl_lines l JOIN public.gl_accounts a ON a.id = l.account_id WHERE l.tenant_id = '3d666d92-f5b4-44c3-a811-270557ad2fc6';
SET LOCAL repair.apply = 'yes';
-- ==============================================================
-- REPAIR (NOT APPLIED; owner's call): past loan EMIs of the DEMO shop only
-- ==============================================================
-- Needs 20270220 first. Touches one shop: 3d666d92-f5b4-44c3-a811-270557ad2fc6.
-- Read-only listing (24 Dec): 7 old LOAN_EMI rows. ONE of them had its
-- interest paid out of the bank twice, 2,569. Only that one is repaired.
-- The other six are listed and left exactly as they are:
--   * the interest expense has no cash-book row of its own: paid once;
--   * the note names interest, but no expense exists: interest is missing
--     from the P&L, and inventing an expense is not this file's job;
--   * the note names no interest (rows put in when the shop was set up).
-- This file stops if it finds anything else.
--
-- TWO RUNS.
--   1. As it is: LIST ONLY. It pairs every old EMI row with its interest
--      expense and stops with the list in the error text ("LIST ONLY,
--      nothing changed: ..."). Nothing is written. Show the owner the list.
--   2. With the line  SET repair.apply = 'yes';  run in the same session
--      first (or put it above this file): it applies, all in one statement.
--
-- The link (not a note prefix and a date alone): the old web payEMI wrote
-- both rows in one go, so an EMI row and its interest expense share
--   the shop; the loan's name ("Loan interest · <loan>");
--   the interest amount (the EMI note's "int ₹<n>");
--   the date; the payment mode (expense payment_method = EMI mode);
--   created within a day of each other.
-- A pair is repaired only when its expense has its own EXPENSE cash-book OUT
-- row (that row is the second payment). Every pair must be one-to-one, one
-- cash row to one expense, and the totals must be the counted 7 old EMIs,
-- 1 to repair, 2,569; anything else stops with nothing changed.
--
-- What run 2 does, in one statement:
--   a. Snapshots, kept until the owner drops them:
--        public._repair_20270220_pairs  the repaired pair
--        public._repair_20270220_emi    its old EMI row, which it posts
--        public._repair_20270220_exp    its interest expense, before
--        public._repair_20270220_txn    the EXPENSE cash row it removes
--        public._repair_20270220_glj / _gll  the interest journal, before
--   b. That interest expense is re-marked payment_method LOAN_EMI
--      (under the pay_loan_emi marker): post_expense_to_ledger removes its
--      second cash/bank OUT row; gl_post_expenses re-posts it Dr 5200 /
--      Cr 2300 instead of Cr 1000.
--   c. That old EMI row gets its journal Dr 2300 / Cr 1000, written here
--      (20270220's trigger posts only rows pay_loan_emi wrote).
-- After: the cash book and GL cash each get back the interest that was paid
-- twice, less the EMI the GL never had; P&L unchanged; 2300 carries that
-- EMI's principal. The repaired rows become read-only like new ones
-- (trg_loan_emi_guard). The other six EMIs still have no journal.
-- Undo: supabase/tests/pay_loan_emi_repair_demo_undo.sql.

DO $repair$
DECLARE
  v_tenant      uuid    := '3d666d92-f5b4-44c3-a811-270557ad2fc6';
  v_want_emis   int     := 7;
  v_want_fix    int     := 1;
  v_want_double numeric := 2569;
  v_apply       boolean := COALESCE(current_setting('repair.apply', true), '') = 'yes';
  v_emis int; v_pairs int; v_dup int; v_fix int; v_rows int; v_double numeric; v_left int; v_j int; v_bad int;
  v_cash_before numeric; v_cash_after numeric; v_list text; v_rest text;
  v_row record; v_journal uuid;
BEGIN
  PERFORM set_config('lock_timeout', '10s', true);
  IF to_regprocedure('public.pay_loan_emi(text,text,text,numeric,date,text)') IS NULL THEN
    RAISE EXCEPTION 'repair: apply 20270220 first';
  END IF;
  IF to_regclass('public._repair_20270220_txn') IS NOT NULL THEN
    RAISE EXCEPTION 'repair: already run (snapshot tables exist)';
  END IF;

  CREATE TEMP TABLE _emi_old ON COMMIT DROP AS
    SELECT t.*, a.name AS loan_name,
           (substring(t.note from 'int ₹([0-9]+(?:\.[0-9]+)?) \+ prin'))::numeric AS note_interest
      FROM public.account_transactions t
      LEFT JOIN public.accounts a ON a.id = t.ref_id AND a.tenant_id = t.tenant_id
     WHERE t.tenant_id = v_tenant AND t.ref_type = 'LOAN_EMI' AND t.id NOT LIKE 'ATX-EMI-%';
  CREATE TEMP TABLE _emi_pairs ON COMMIT DROP AS
    SELECT m.id AS emi_id, e.id AS exp_id, m.date AS emi_date, m.amount AS emi_amount,
           e.amount AS interest, e.payment_method, m.loan_name
      FROM _emi_old m
      JOIN public.expenses e
        ON e.tenant_id = m.tenant_id AND e.deleted_at IS NULL AND e.category = 'Interest'
       AND e.note = 'Loan interest · ' || m.loan_name
       AND e.amount = m.note_interest
       AND left(e.date, 10) = m.date::text
       AND upper(btrim(e.payment_method)) = upper(btrim(m.mode))
       AND e.created_at BETWEEN m.created_at - interval '1 day' AND m.created_at + interval '1 day';

  SELECT count(*) INTO v_emis FROM _emi_old;
  SELECT count(*) INTO v_pairs FROM _emi_pairs;
  SELECT count(*) INTO v_dup FROM (
    SELECT emi_id FROM _emi_pairs GROUP BY 1 HAVING count(*) > 1
    UNION ALL SELECT exp_id FROM _emi_pairs GROUP BY 1 HAVING count(*) > 1) x;
  -- paid twice = the interest expense has its own cash-book row
  CREATE TEMP TABLE _emi_fix ON COMMIT DROP AS
    SELECT p.* FROM _emi_pairs p WHERE EXISTS (
      SELECT 1 FROM public.account_transactions t
       WHERE t.tenant_id = v_tenant AND t.ref_type = 'EXPENSE' AND t.direction = 'OUT' AND t.ref_id = p.exp_id);
  SELECT count(*) INTO v_fix FROM _emi_fix;
  SELECT count(*), COALESCE(sum(t.amount), 0) INTO v_rows, v_double FROM public.account_transactions t
   WHERE t.tenant_id = v_tenant AND t.ref_type = 'EXPENSE' AND t.ref_id IN (SELECT exp_id FROM _emi_fix);
  SELECT string_agg(format('[%s %s EMI %s ↔ %s interest %s %s]', p.emi_date, p.loan_name, p.emi_id, p.exp_id, p.interest, p.payment_method),
                    ' ' ORDER BY p.emi_date, p.emi_id)
    INTO v_list FROM _emi_fix p;
  SELECT string_agg(format('[%s %s EMI %s: %s]', m.date, m.loan_name, m.id,
           CASE WHEN EXISTS (SELECT 1 FROM _emi_pairs p WHERE p.emi_id = m.id) THEN 'interest ' || m.note_interest || ' paid once'
                WHEN COALESCE(m.note_interest, 0) > 0 THEN 'interest ' || m.note_interest || ', no expense exists'
                ELSE 'no interest in its note' END), ' ' ORDER BY m.date, m.id)
    INTO v_rest FROM _emi_old m WHERE m.id NOT IN (SELECT emi_id FROM _emi_fix);

  IF v_dup > 0 OR v_emis <> v_want_emis OR v_fix <> v_want_fix OR v_rows <> v_fix OR v_double <> v_want_double THEN
    RAISE EXCEPTION 'repair: expected % old EMIs, % to repair, % paid twice; found % old EMIs, % pairs, % ambiguous, % to repair with % cash rows, % paid twice; nothing changed. To repair: %. Not repaired: %',
      v_want_emis, v_want_fix, v_want_double, v_emis, v_pairs, v_dup, v_fix, v_rows, v_double, COALESCE(v_list, 'none'), COALESCE(v_rest, 'none');
  END IF;
  IF NOT v_apply THEN
    RAISE EXCEPTION 'LIST ONLY, nothing changed: % old EMIs, % to repair, % paid twice. To repair: %. Not repaired: %',
      v_emis, v_fix, v_double, v_list, COALESCE(v_rest, 'none')
      USING HINT = 'Check the lists with the owner, then run again after: SET repair.apply = ''yes'';';
  END IF;

  -- a. snapshots
  PERFORM public.gl_loans_account(v_tenant);
  CREATE TABLE public._repair_20270220_pairs AS SELECT * FROM _emi_fix;
  CREATE TABLE public._repair_20270220_emi AS
    SELECT t.* FROM public.account_transactions t WHERE t.tenant_id = v_tenant AND t.id IN (SELECT emi_id FROM _emi_fix);
  CREATE TABLE public._repair_20270220_exp AS
    SELECT e.* FROM public.expenses e WHERE e.tenant_id = v_tenant AND e.id IN (SELECT exp_id FROM _emi_fix);
  CREATE TABLE public._repair_20270220_txn AS
    SELECT t.* FROM public.account_transactions t
     WHERE t.tenant_id = v_tenant AND t.ref_type = 'EXPENSE' AND t.ref_id IN (SELECT exp_id FROM _emi_fix);
  CREATE TABLE public._repair_20270220_glj AS
    SELECT j.* FROM public.gl_journals j
     WHERE j.tenant_id = v_tenant AND j.reference_type = 'EXPENSE' AND j.reference_id IN (SELECT exp_id FROM _emi_fix);
  CREATE TABLE public._repair_20270220_gll AS
    SELECT l.* FROM public.gl_lines l WHERE l.journal_id IN (SELECT id FROM public._repair_20270220_glj);
  REVOKE ALL ON public._repair_20270220_pairs, public._repair_20270220_emi, public._repair_20270220_exp,
                public._repair_20270220_txn, public._repair_20270220_glj, public._repair_20270220_gll
    FROM PUBLIC, anon, authenticated;

  SELECT COALESCE(sum(l.credit - l.debit), 0) INTO v_cash_before
    FROM public.gl_lines l WHERE l.tenant_id = v_tenant AND l.account_id = public.gl_account_id(v_tenant, '1000');

  -- b. interest: no second cash row; accrues on the loan
  PERFORM set_config('app.loan_emi', 'on', true);
  UPDATE public.expenses SET payment_method = 'LOAN_EMI'
   WHERE tenant_id = v_tenant AND id IN (SELECT exp_id FROM _emi_fix);
  PERFORM set_config('app.loan_emi', '', true);

  -- c. the EMI journal for its old row
  FOR v_row IN SELECT * FROM public._repair_20270220_emi WHERE direction = 'OUT' AND COALESCE(amount, 0) > 0 LOOP
    PERFORM public.gl_drop_source_journal(v_tenant, 'LOAN_EMI', v_row.id);
    INSERT INTO public.gl_journals (tenant_id, date, reference_type, reference_id, description)
    VALUES (v_tenant, v_row.date, 'LOAN_EMI', v_row.id, COALESCE(v_row.note, 'Loan payment'))
    RETURNING id INTO v_journal;
    INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, debit)
    VALUES (v_tenant, v_journal, public.gl_loans_account(v_tenant), v_row.amount);
    INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, credit)
    VALUES (v_tenant, v_journal, public.gl_account_id(v_tenant, '1000'), v_row.amount);
  END LOOP;

  -- checks
  SELECT count(*) INTO v_left FROM public.account_transactions
   WHERE tenant_id = v_tenant AND ref_type = 'EXPENSE' AND ref_id IN (SELECT exp_id FROM _emi_fix);
  SELECT count(*) INTO v_j FROM public.gl_journals
   WHERE tenant_id = v_tenant AND reference_type = 'LOAN_EMI' AND reference_id IN (SELECT id FROM _emi_old);
  SELECT COALESCE(sum(l.credit - l.debit), 0) INTO v_cash_after
    FROM public.gl_lines l WHERE l.tenant_id = v_tenant AND l.account_id = public.gl_account_id(v_tenant, '1000');
  SELECT count(*) INTO v_bad FROM (
    SELECT l.journal_id FROM public.gl_lines l WHERE l.tenant_id = v_tenant GROUP BY 1 HAVING sum(l.debit) <> sum(l.credit)) x;
  IF v_left <> 0 OR v_j <> v_fix OR v_bad <> 0
     OR v_cash_after - v_cash_before
        <> (SELECT COALESCE(sum(amount), 0) FROM public._repair_20270220_emi WHERE direction = 'OUT')
           - (SELECT COALESCE(sum(amount), 0) FROM public._repair_20270220_exp) THEN
    RAISE EXCEPTION 'repair self-check failed: cash rows left %, EMI journals %, unbalanced %, GL cash credit change % (want EMIs - interest)',
      v_left, v_j, v_bad, v_cash_after - v_cash_before;
  END IF;
  RAISE NOTICE 'repair done: % EMI posted, % interest expense re-marked, % paid twice removed. Not repaired: %', v_fix, v_fix, v_double, COALESCE(v_rest, 'none');
END
$repair$;

DO $mid$
DECLARE t uuid := '3d666d92-f5b4-44c3-a811-270557ad2fc6'; r text;
BEGIN
  SELECT string_agg(ref_id, ',' ORDER BY ref_id) INTO r FROM public.account_transactions WHERE tenant_id = t AND ref_type = 'EXPENSE';
  IF r IS DISTINCT FROM 'RB-DECOY' THEN RAISE EXCEPTION 'FAIL after repair: interest cash rows are %, want the look-alike only', r; END IF;
  SELECT string_agg(id, ',' ORDER BY id) INTO r FROM public.expenses WHERE tenant_id = t AND payment_method = 'LOAN_EMI';
  IF r IS DISTINCT FROM 'RB-INT-7' THEN RAISE EXCEPTION 'FAIL re-marked: %', r; END IF;
  SELECT string_agg(reference_id, ',' ORDER BY reference_id) INTO r FROM public.gl_journals WHERE tenant_id = t AND reference_type = 'LOAN_EMI';
  IF r IS DISTINCT FROM 'RB-EMI-7' THEN RAISE EXCEPTION 'FAIL EMI journals: %', r; END IF;
  -- nothing else moved: every row that is not the pair reads as before
  SELECT string_agg(f.s, ' ; ') INTO r FROM fp0 f WHERE f.k IN ('atx', 'exp') AND f.s NOT LIKE 'RB-INT-7/%' AND f.s NOT LIKE '%/EXPENSE/2569/%' AND NOT EXISTS (
    SELECT 1 FROM public.account_transactions x WHERE f.k = 'atx' AND f.s = x.id || '/' || x.ref_type || '/' || x.amount::text || '/' || COALESCE(x.updated_at::text, '')
    UNION ALL SELECT 1 FROM public.expenses x WHERE f.k = 'exp' AND f.s = x.id || '/' || x.payment_method || '/' || x.amount::text || '/' || COALESCE(x.updated_at::text, '') || '/' || COALESCE(x.deleted_at::text, ''));
  IF r IS NOT NULL THEN RAISE EXCEPTION 'FAIL rows that are not repaired changed: %', r; END IF;
  IF (SELECT sum(l.credit - l.debit) FROM public.gl_lines l WHERE l.tenant_id = t AND l.account_id = public.gl_account_id(t, '1000')) <> 16607 + 2569 THEN RAISE EXCEPTION 'FAIL after repair: GL cash is not the EMI + the look-alike'; END IF;
  IF (SELECT sum(l.debit - l.credit) FROM public.gl_lines l WHERE l.tenant_id = t AND l.account_id = public.gl_account_id(t, '2300')) <> 14038 THEN RAISE EXCEPTION 'FAIL after repair: 2300 is not the principal'; END IF;
  IF (SELECT sum(l.debit - l.credit) FROM public.gl_lines l WHERE l.tenant_id = t AND l.account_id = public.gl_account_id(t, '5200')) <> 2569 + 2569 THEN RAISE EXCEPTION 'FAIL after repair: interest changed'; END IF;
  IF (SELECT count(*) FROM (SELECT journal_id FROM public.gl_lines WHERE tenant_id = t GROUP BY 1 HAVING sum(debit) <> sum(credit)) x) <> 0 THEN RAISE EXCEPTION 'FAIL unbalanced'; END IF;
  -- repaired rows are read-only for clients now
  BEGIN
    UPDATE public.account_transactions SET amount = 1 WHERE id = 'RB-EMI-7';
    RAISE EXCEPTION 'FAIL repaired EMI row editable';
  EXCEPTION WHEN others THEN
    IF SQLERRM NOT LIKE '%cannot be changed%' THEN RAISE; END IF;
  END;
  BEGIN
    UPDATE public.expenses SET amount = 1 WHERE id = 'RB-INT-7';
    RAISE EXCEPTION 'FAIL repaired interest editable';
  EXCEPTION WHEN others THEN
    IF SQLERRM NOT LIKE '%cannot be changed%' THEN RAISE; END IF;
  END;
  -- running it twice is refused
  BEGIN
-- ==============================================================
-- REPAIR (NOT APPLIED; owner's call): past loan EMIs of the DEMO shop only
-- ==============================================================
-- Needs 20270220 first. Touches one shop: 3d666d92-f5b4-44c3-a811-270557ad2fc6.
-- Read-only listing (24 Dec): 7 old LOAN_EMI rows. ONE of them had its
-- interest paid out of the bank twice, 2,569. Only that one is repaired.
-- The other six are listed and left exactly as they are:
--   * the interest expense has no cash-book row of its own: paid once;
--   * the note names interest, but no expense exists: interest is missing
--     from the P&L, and inventing an expense is not this file's job;
--   * the note names no interest (rows put in when the shop was set up).
-- This file stops if it finds anything else.
--
-- TWO RUNS.
--   1. As it is: LIST ONLY. It pairs every old EMI row with its interest
--      expense and stops with the list in the error text ("LIST ONLY,
--      nothing changed: ..."). Nothing is written. Show the owner the list.
--   2. With the line  SET repair.apply = 'yes';  run in the same session
--      first (or put it above this file): it applies, all in one statement.
--
-- The link (not a note prefix and a date alone): the old web payEMI wrote
-- both rows in one go, so an EMI row and its interest expense share
--   the shop; the loan's name ("Loan interest · <loan>");
--   the interest amount (the EMI note's "int ₹<n>");
--   the date; the payment mode (expense payment_method = EMI mode);
--   created within a day of each other.
-- A pair is repaired only when its expense has its own EXPENSE cash-book OUT
-- row (that row is the second payment). Every pair must be one-to-one, one
-- cash row to one expense, and the totals must be the counted 7 old EMIs,
-- 1 to repair, 2,569; anything else stops with nothing changed.
--
-- What run 2 does, in one statement:
--   a. Snapshots, kept until the owner drops them:
--        public._repair_20270220_pairs  the repaired pair
--        public._repair_20270220_emi    its old EMI row, which it posts
--        public._repair_20270220_exp    its interest expense, before
--        public._repair_20270220_txn    the EXPENSE cash row it removes
--        public._repair_20270220_glj / _gll  the interest journal, before
--   b. That interest expense is re-marked payment_method LOAN_EMI
--      (under the pay_loan_emi marker): post_expense_to_ledger removes its
--      second cash/bank OUT row; gl_post_expenses re-posts it Dr 5200 /
--      Cr 2300 instead of Cr 1000.
--   c. That old EMI row gets its journal Dr 2300 / Cr 1000, written here
--      (20270220's trigger posts only rows pay_loan_emi wrote).
-- After: the cash book and GL cash each get back the interest that was paid
-- twice, less the EMI the GL never had; P&L unchanged; 2300 carries that
-- EMI's principal. The repaired rows become read-only like new ones
-- (trg_loan_emi_guard). The other six EMIs still have no journal.
-- Undo: supabase/tests/pay_loan_emi_repair_demo_undo.sql.

DO $repair$
DECLARE
  v_tenant      uuid    := '3d666d92-f5b4-44c3-a811-270557ad2fc6';
  v_want_emis   int     := 7;
  v_want_fix    int     := 1;
  v_want_double numeric := 2569;
  v_apply       boolean := COALESCE(current_setting('repair.apply', true), '') = 'yes';
  v_emis int; v_pairs int; v_dup int; v_fix int; v_rows int; v_double numeric; v_left int; v_j int; v_bad int;
  v_cash_before numeric; v_cash_after numeric; v_list text; v_rest text;
  v_row record; v_journal uuid;
BEGIN
  PERFORM set_config('lock_timeout', '10s', true);
  IF to_regprocedure('public.pay_loan_emi(text,text,text,numeric,date,text)') IS NULL THEN
    RAISE EXCEPTION 'repair: apply 20270220 first';
  END IF;
  IF to_regclass('public._repair_20270220_txn') IS NOT NULL THEN
    RAISE EXCEPTION 'repair: already run (snapshot tables exist)';
  END IF;

  CREATE TEMP TABLE _emi_old ON COMMIT DROP AS
    SELECT t.*, a.name AS loan_name,
           (substring(t.note from 'int ₹([0-9]+(?:\.[0-9]+)?) \+ prin'))::numeric AS note_interest
      FROM public.account_transactions t
      LEFT JOIN public.accounts a ON a.id = t.ref_id AND a.tenant_id = t.tenant_id
     WHERE t.tenant_id = v_tenant AND t.ref_type = 'LOAN_EMI' AND t.id NOT LIKE 'ATX-EMI-%';
  CREATE TEMP TABLE _emi_pairs ON COMMIT DROP AS
    SELECT m.id AS emi_id, e.id AS exp_id, m.date AS emi_date, m.amount AS emi_amount,
           e.amount AS interest, e.payment_method, m.loan_name
      FROM _emi_old m
      JOIN public.expenses e
        ON e.tenant_id = m.tenant_id AND e.deleted_at IS NULL AND e.category = 'Interest'
       AND e.note = 'Loan interest · ' || m.loan_name
       AND e.amount = m.note_interest
       AND left(e.date, 10) = m.date::text
       AND upper(btrim(e.payment_method)) = upper(btrim(m.mode))
       AND e.created_at BETWEEN m.created_at - interval '1 day' AND m.created_at + interval '1 day';

  SELECT count(*) INTO v_emis FROM _emi_old;
  SELECT count(*) INTO v_pairs FROM _emi_pairs;
  SELECT count(*) INTO v_dup FROM (
    SELECT emi_id FROM _emi_pairs GROUP BY 1 HAVING count(*) > 1
    UNION ALL SELECT exp_id FROM _emi_pairs GROUP BY 1 HAVING count(*) > 1) x;
  -- paid twice = the interest expense has its own cash-book row
  CREATE TEMP TABLE _emi_fix ON COMMIT DROP AS
    SELECT p.* FROM _emi_pairs p WHERE EXISTS (
      SELECT 1 FROM public.account_transactions t
       WHERE t.tenant_id = v_tenant AND t.ref_type = 'EXPENSE' AND t.direction = 'OUT' AND t.ref_id = p.exp_id);
  SELECT count(*) INTO v_fix FROM _emi_fix;
  SELECT count(*), COALESCE(sum(t.amount), 0) INTO v_rows, v_double FROM public.account_transactions t
   WHERE t.tenant_id = v_tenant AND t.ref_type = 'EXPENSE' AND t.ref_id IN (SELECT exp_id FROM _emi_fix);
  SELECT string_agg(format('[%s %s EMI %s ↔ %s interest %s %s]', p.emi_date, p.loan_name, p.emi_id, p.exp_id, p.interest, p.payment_method),
                    ' ' ORDER BY p.emi_date, p.emi_id)
    INTO v_list FROM _emi_fix p;
  SELECT string_agg(format('[%s %s EMI %s: %s]', m.date, m.loan_name, m.id,
           CASE WHEN EXISTS (SELECT 1 FROM _emi_pairs p WHERE p.emi_id = m.id) THEN 'interest ' || m.note_interest || ' paid once'
                WHEN COALESCE(m.note_interest, 0) > 0 THEN 'interest ' || m.note_interest || ', no expense exists'
                ELSE 'no interest in its note' END), ' ' ORDER BY m.date, m.id)
    INTO v_rest FROM _emi_old m WHERE m.id NOT IN (SELECT emi_id FROM _emi_fix);

  IF v_dup > 0 OR v_emis <> v_want_emis OR v_fix <> v_want_fix OR v_rows <> v_fix OR v_double <> v_want_double THEN
    RAISE EXCEPTION 'repair: expected % old EMIs, % to repair, % paid twice; found % old EMIs, % pairs, % ambiguous, % to repair with % cash rows, % paid twice; nothing changed. To repair: %. Not repaired: %',
      v_want_emis, v_want_fix, v_want_double, v_emis, v_pairs, v_dup, v_fix, v_rows, v_double, COALESCE(v_list, 'none'), COALESCE(v_rest, 'none');
  END IF;
  IF NOT v_apply THEN
    RAISE EXCEPTION 'LIST ONLY, nothing changed: % old EMIs, % to repair, % paid twice. To repair: %. Not repaired: %',
      v_emis, v_fix, v_double, v_list, COALESCE(v_rest, 'none')
      USING HINT = 'Check the lists with the owner, then run again after: SET repair.apply = ''yes'';';
  END IF;

  -- a. snapshots
  PERFORM public.gl_loans_account(v_tenant);
  CREATE TABLE public._repair_20270220_pairs AS SELECT * FROM _emi_fix;
  CREATE TABLE public._repair_20270220_emi AS
    SELECT t.* FROM public.account_transactions t WHERE t.tenant_id = v_tenant AND t.id IN (SELECT emi_id FROM _emi_fix);
  CREATE TABLE public._repair_20270220_exp AS
    SELECT e.* FROM public.expenses e WHERE e.tenant_id = v_tenant AND e.id IN (SELECT exp_id FROM _emi_fix);
  CREATE TABLE public._repair_20270220_txn AS
    SELECT t.* FROM public.account_transactions t
     WHERE t.tenant_id = v_tenant AND t.ref_type = 'EXPENSE' AND t.ref_id IN (SELECT exp_id FROM _emi_fix);
  CREATE TABLE public._repair_20270220_glj AS
    SELECT j.* FROM public.gl_journals j
     WHERE j.tenant_id = v_tenant AND j.reference_type = 'EXPENSE' AND j.reference_id IN (SELECT exp_id FROM _emi_fix);
  CREATE TABLE public._repair_20270220_gll AS
    SELECT l.* FROM public.gl_lines l WHERE l.journal_id IN (SELECT id FROM public._repair_20270220_glj);
  REVOKE ALL ON public._repair_20270220_pairs, public._repair_20270220_emi, public._repair_20270220_exp,
                public._repair_20270220_txn, public._repair_20270220_glj, public._repair_20270220_gll
    FROM PUBLIC, anon, authenticated;

  SELECT COALESCE(sum(l.credit - l.debit), 0) INTO v_cash_before
    FROM public.gl_lines l WHERE l.tenant_id = v_tenant AND l.account_id = public.gl_account_id(v_tenant, '1000');

  -- b. interest: no second cash row; accrues on the loan
  PERFORM set_config('app.loan_emi', 'on', true);
  UPDATE public.expenses SET payment_method = 'LOAN_EMI'
   WHERE tenant_id = v_tenant AND id IN (SELECT exp_id FROM _emi_fix);
  PERFORM set_config('app.loan_emi', '', true);

  -- c. the EMI journal for its old row
  FOR v_row IN SELECT * FROM public._repair_20270220_emi WHERE direction = 'OUT' AND COALESCE(amount, 0) > 0 LOOP
    PERFORM public.gl_drop_source_journal(v_tenant, 'LOAN_EMI', v_row.id);
    INSERT INTO public.gl_journals (tenant_id, date, reference_type, reference_id, description)
    VALUES (v_tenant, v_row.date, 'LOAN_EMI', v_row.id, COALESCE(v_row.note, 'Loan payment'))
    RETURNING id INTO v_journal;
    INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, debit)
    VALUES (v_tenant, v_journal, public.gl_loans_account(v_tenant), v_row.amount);
    INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, credit)
    VALUES (v_tenant, v_journal, public.gl_account_id(v_tenant, '1000'), v_row.amount);
  END LOOP;

  -- checks
  SELECT count(*) INTO v_left FROM public.account_transactions
   WHERE tenant_id = v_tenant AND ref_type = 'EXPENSE' AND ref_id IN (SELECT exp_id FROM _emi_fix);
  SELECT count(*) INTO v_j FROM public.gl_journals
   WHERE tenant_id = v_tenant AND reference_type = 'LOAN_EMI' AND reference_id IN (SELECT id FROM _emi_old);
  SELECT COALESCE(sum(l.credit - l.debit), 0) INTO v_cash_after
    FROM public.gl_lines l WHERE l.tenant_id = v_tenant AND l.account_id = public.gl_account_id(v_tenant, '1000');
  SELECT count(*) INTO v_bad FROM (
    SELECT l.journal_id FROM public.gl_lines l WHERE l.tenant_id = v_tenant GROUP BY 1 HAVING sum(l.debit) <> sum(l.credit)) x;
  IF v_left <> 0 OR v_j <> v_fix OR v_bad <> 0
     OR v_cash_after - v_cash_before
        <> (SELECT COALESCE(sum(amount), 0) FROM public._repair_20270220_emi WHERE direction = 'OUT')
           - (SELECT COALESCE(sum(amount), 0) FROM public._repair_20270220_exp) THEN
    RAISE EXCEPTION 'repair self-check failed: cash rows left %, EMI journals %, unbalanced %, GL cash credit change % (want EMIs - interest)',
      v_left, v_j, v_bad, v_cash_after - v_cash_before;
  END IF;
  RAISE NOTICE 'repair done: % EMI posted, % interest expense re-marked, % paid twice removed. Not repaired: %', v_fix, v_fix, v_double, COALESCE(v_rest, 'none');
END
$repair$;

    RAISE EXCEPTION 'FAIL second run not refused';
  EXCEPTION WHEN others THEN
    IF SQLERRM NOT LIKE '%already run%' THEN RAISE; END IF;
  END;
END $mid$;
-- ==============================================================
-- UNDO the demo-shop EMI repair (pay_loan_emi_repair_demo.sql)
-- ==============================================================
-- Puts back exactly what the snapshots hold, in one statement:
--   * the EMI journal the repair wrote is dropped;
--   * the interest expense gets its old payment method AND updated_at;
--   * the removed EXPENSE cash row comes back with its own id;
--   * the interest journal comes back as it was (same id and lines).
-- Rows go back with the triggers standing aside (app.restoring) and the
-- updated_at trigger on expenses switched off for that one update.
-- Drops the snapshot tables at the end.

DO $undo$
DECLARE
  v_tenant uuid := '3d666d92-f5b4-44c3-a811-270557ad2fc6';
  v_row record;
  v_n int;
BEGIN
  PERFORM set_config('lock_timeout', '10s', true);
  IF to_regclass('public._repair_20270220_txn') IS NULL THEN
    RAISE EXCEPTION 'undo: the repair was not run (no snapshot tables)';
  END IF;

  -- GL: the repair's journals out (old EMI rows, re-posted interest)
  FOR v_row IN SELECT id FROM public._repair_20270220_emi LOOP
    PERFORM public.gl_drop_source_journal(v_tenant, 'LOAN_EMI', v_row.id);
  END LOOP;
  FOR v_row IN SELECT id FROM public._repair_20270220_exp LOOP
    PERFORM public.gl_drop_source_journal(v_tenant, 'EXPENSE', v_row.id);
  END LOOP;

  -- rows back exactly, triggers standing aside. A restore flag would be
  -- written by the plan lock (lock line) for a locked shop: say it is noted.
  PERFORM set_config('app.restoring', 'on', true);
  PERFORM set_config('plan_lock.restore_noted', '1', true);
  ALTER TABLE public.expenses DISABLE TRIGGER trg_set_updated_at;
  UPDATE public.expenses e SET payment_method = s.payment_method, updated_at = s.updated_at
    FROM public._repair_20270220_exp s
   WHERE e.id = s.id AND e.tenant_id = v_tenant;
  ALTER TABLE public.expenses ENABLE TRIGGER trg_set_updated_at;
  INSERT INTO public.account_transactions SELECT * FROM public._repair_20270220_txn;
  INSERT INTO public.gl_journals SELECT * FROM public._repair_20270220_glj;
  INSERT INTO public.gl_lines SELECT * FROM public._repair_20270220_gll;
  PERFORM set_config('app.restoring', '', true);

  SELECT count(*) INTO v_n FROM public.account_transactions
   WHERE tenant_id = v_tenant AND ref_type = 'EXPENSE' AND ref_id IN (SELECT id FROM public._repair_20270220_exp);
  IF v_n <> (SELECT count(*) FROM public._repair_20270220_txn) THEN
    RAISE EXCEPTION 'undo self-check: % cash rows, want %', v_n, (SELECT count(*) FROM public._repair_20270220_txn);
  END IF;
  IF EXISTS (SELECT 1 FROM public.gl_journals WHERE tenant_id = v_tenant AND reference_type = 'LOAN_EMI'
              AND reference_id IN (SELECT id FROM public._repair_20270220_emi)) THEN
    RAISE EXCEPTION 'undo self-check: EMI journals left';
  END IF;

  DROP TABLE public._repair_20270220_pairs, public._repair_20270220_emi, public._repair_20270220_exp,
             public._repair_20270220_txn, public._repair_20270220_glj, public._repair_20270220_gll;
END
$undo$;

CREATE TEMP TABLE fp1 AS
  SELECT 'atx' k, id || '/' || ref_type || '/' || amount::text || '/' || COALESCE(updated_at::text, '') s FROM public.account_transactions WHERE tenant_id = '3d666d92-f5b4-44c3-a811-270557ad2fc6'
  UNION ALL SELECT 'exp', id || '/' || payment_method || '/' || amount::text || '/' || COALESCE(updated_at::text, '') || '/' || COALESCE(deleted_at::text, '') FROM public.expenses WHERE tenant_id = '3d666d92-f5b4-44c3-a811-270557ad2fc6'
  UNION ALL SELECT 'glj', id::text || '/' || reference_type || '/' || reference_id FROM public.gl_journals WHERE tenant_id = '3d666d92-f5b4-44c3-a811-270557ad2fc6'
  UNION ALL SELECT 'gll', l.journal_id::text || '/' || a.code || '/' || l.debit::text || '/' || l.credit::text FROM public.gl_lines l JOIN public.gl_accounts a ON a.id = l.account_id WHERE l.tenant_id = '3d666d92-f5b4-44c3-a811-270557ad2fc6';

DO $end$
DECLARE d int;
BEGIN
  SELECT count(*) INTO d FROM ((SELECT * FROM fp0 EXCEPT SELECT * FROM fp1) UNION ALL (SELECT * FROM fp1 EXCEPT SELECT * FROM fp0)) x;
  IF d <> 0 THEN RAISE EXCEPTION 'FAIL undo is not exact: % fingerprint rows differ: %', d,
    (SELECT string_agg(k || ':' || s, ' ; ') FROM ((SELECT *, 'before' w FROM fp0 EXCEPT SELECT *, 'before' FROM fp1) UNION ALL (SELECT *, 'after' FROM fp1 EXCEPT SELECT *, 'after' FROM fp0)) y); END IF;
  IF (SELECT count(*) FROM fp0 WHERE k = 'exp' AND s LIKE '%2026-%+%') <> 6 THEN RAISE EXCEPTION 'FAIL fingerprint has no updated_at'; END IF;
  IF to_regclass('public._repair_20270220_txn') IS NOT NULL THEN RAISE EXCEPTION 'FAIL snapshots left'; END IF;
  RAISE EXCEPTION 'ALL OK (rolled back): repairs only the interest paid twice (look-alike, seeded rows, the pair paid once and the two without an expense left as they were); posts that EMI, 2300 = its principal, P&L unchanged, repaired rows read-only, second run refused; undo exact incl. updated_at, ids and journals';
END $end$;

ROLLBACK;
