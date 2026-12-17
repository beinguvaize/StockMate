-- ==============================================================
-- pay_loan_emi (20270220): one EMI in the cash book, the GL and the P&L
-- ==============================================================
-- One DO block ending in RAISE EXCEPTION: always rolls back. DEV only.
-- Loan 10,000 at 2.4% a year (0.2% a month): first EMI of 1,000 is
-- interest 20 + principal 980, paid from a bank account opened at 10,000.
--
--   c1  one EMI: cash book OUT 1,000 once (no second row for the interest);
--       interest expense 20 marked LOAN_EMI; GL Cr 1000 = 1,000,
--       2300 net Dr 980 (the principal), 5200 Dr 20; P&L expenses 20;
--       every journal balances
--   c2  same key again: replay, nothing new written
--   c3  second EMI: interest on what is still owed (9,020 -> 18)
--   c4  only the server writes these: a direct LOAN_EMI row, a direct
--       LOAN_EMI expense, and switching the interest to BANK are refused;
--       changing the interest amount re-posts only its own journal
--   c5  refusals: paying from the loan itself, from another shop's account,
--       another shop's loan, a bad key, no date
--   c6  a shop restore stands aside (direct rows go in, no journal)
--   c7  deleting the interest drops its journal and pays nothing

CREATE OR REPLACE FUNCTION pg_temp.eqt(p_label text, p_got text, p_want text) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  IF p_got IS DISTINCT FROM p_want THEN
    RAISE EXCEPTION 'FAIL %: got % want %', p_label, p_got, p_want;
  END IF;
END $$;

CREATE OR REPLACE FUNCTION pg_temp.as_user(p_user uuid) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claims', CASE WHEN p_user IS NULL THEN '' ELSE json_build_object('sub', p_user, 'role', 'authenticated')::text END, true);
  PERFORM set_config('request.jwt.claim.sub', COALESCE(p_user::text, ''), true);
  PERFORM set_config('request.jwt.claim.role', CASE WHEN p_user IS NULL THEN '' ELSE 'authenticated' END, true);
END $$;

CREATE OR REPLACE FUNCTION pg_temp.try_sql(p_sql text) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE v_msg text; v_hint text;
BEGIN
  EXECUTE p_sql;
  RETURN NULL;
EXCEPTION WHEN others THEN
  GET STACKED DIAGNOSTICS v_msg = MESSAGE_TEXT, v_hint = PG_EXCEPTION_HINT;
  RETURN COALESCE(NULLIF(v_hint, ''), v_msg);
END $$;

-- GL sums for one shop and one code: debit - credit
CREATE OR REPLACE FUNCTION pg_temp.gl(p_tenant uuid, p_code text, p_side text) RETURNS numeric
LANGUAGE sql AS $$
  SELECT trim_scale(COALESCE(sum(CASE p_side WHEN 'D' THEN l.debit WHEN 'C' THEN l.credit ELSE l.debit - l.credit END), 0))
    FROM public.gl_lines l JOIN public.gl_accounts a ON a.id = l.account_id
   WHERE l.tenant_id = p_tenant AND a.code = p_code
$$;

DO $t$
DECLARE
  tag text := substr(md5(gen_random_uuid()::text), 1, 8);
  tP uuid := gen_random_uuid(); uP uuid := gen_random_uuid();
  tQ uuid := gen_random_uuid(); uQ uuid := gen_random_uuid();
  d  date := DATE '2026-12-10';
  k1 text := 'k1' || tag || 'aaaa';
  k2 text := 'k2' || tag || 'bbbb';
  res jsonb;
  r text;
  ok text[] := '{}';
BEGIN
  INSERT INTO public.tenants (id, name, slug, plan, status, plan_paid_until) VALUES
    (tP, 'emi test ' || tag, 'emi-p-' || tag, 'PRO', 'ACTIVE', now() + interval '60 days'),
    (tQ, 'emi other ' || tag, 'emi-q-' || tag, 'PRO', 'ACTIVE', now() + interval '60 days');
  PERFORM pg_temp.eqt('new shop gets 2300', (public.gl_account_id(tP, '2300') IS NOT NULL)::text, 'true');
  PERFORM set_config('app.restoring', 'on', true);
  INSERT INTO public.users (id, name, tenant_id, roles, status) VALUES
    (uP::text, 'owner', tP, ARRAY['OWNER'], 'ACTIVE'), (uQ::text, 'other', tQ, ARRAY['OWNER'], 'ACTIVE');
  INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance) VALUES
    ('BK' || tag, tP, 'Bank', 'BANK', 10000), ('CS' || tag, tP, 'Cash', 'CASH', 0),
    ('BQ' || tag, tQ, 'Other bank', 'BANK', 0);
  INSERT INTO public.accounts (id, tenant_id, name, type, loan_principal, loan_rate, loan_tenure_months, loan_emi, loan_start) VALUES
    ('LN' || tag, tP, 'Van loan', 'LOAN', 10000, 2.4, 10, 1000, d - 30),
    ('LQ' || tag, tQ, 'Other loan', 'LOAN', 5000, 12, 5, 1030, d - 30);
  PERFORM set_config('app.restoring', '', true);
  PERFORM pg_temp.as_user(uP);

  -- c1
  res := public.pay_loan_emi(k1, 'LN' || tag, 'BK' || tag, 1000, d, 'BANK');
  PERFORM pg_temp.eqt('c1 figures', format('%s/%s/%s/%s', res->>'amount', res->>'interest', res->>'principal', res->>'replay'), '1000/20/980/false');
  PERFORM pg_temp.eqt('c1 outstanding after', res->>'outstanding_after', '9020');
  PERFORM pg_temp.eqt('c1 cash book OUT from the bank',
    (SELECT sum(amount)::text FROM public.account_transactions WHERE tenant_id = tP AND account_id = 'BK' || tag AND direction = 'OUT'), '1000');
  PERFORM pg_temp.eqt('c1 no cash row for the interest',
    (SELECT count(*)::text FROM public.account_transactions WHERE tenant_id = tP AND ref_type = 'EXPENSE'), '0');
  PERFORM pg_temp.eqt('c1 bank balance', (10000 - (SELECT sum(amount) FROM public.account_transactions WHERE tenant_id = tP AND account_id = 'BK' || tag AND direction = 'OUT'))::text, '9000');
  PERFORM pg_temp.eqt('c1 interest expense',
    (SELECT format('%s/%s/%s/%s', amount, category, payment_method, note) FROM public.expenses WHERE tenant_id = tP),
    '20/Interest/LOAN_EMI/Loan interest · Van loan');
  PERFORM pg_temp.eqt('c1 EMI note',
    (SELECT note FROM public.account_transactions WHERE tenant_id = tP AND ref_type = 'LOAN_EMI'), 'Loan payment · Van loan (int ₹20 + prin ₹980)');
  PERFORM pg_temp.eqt('c1 GL cash credited once', pg_temp.gl(tP, '1000', 'C')::text, '1000');
  PERFORM pg_temp.eqt('c1 GL cash debited', pg_temp.gl(tP, '1000', 'D')::text, '0');
  PERFORM pg_temp.eqt('c1 GL loan net = principal', pg_temp.gl(tP, '2300', 'N')::text, '980');
  PERFORM pg_temp.eqt('c1 GL interest', pg_temp.gl(tP, '5200', 'N')::text, '20');
  PERFORM pg_temp.eqt('c1 journals', (SELECT string_agg(reference_type, ',' ORDER BY reference_type) FROM public.gl_journals WHERE tenant_id = tP), 'EXPENSE,LOAN_EMI');
  PERFORM pg_temp.eqt('c1 balanced', (SELECT count(*)::text FROM (SELECT journal_id FROM public.gl_lines WHERE tenant_id = tP GROUP BY 1 HAVING sum(debit) <> sum(credit)) x), '0');
  PERFORM pg_temp.eqt('c1 P&L expenses', (SELECT trim_scale(expenses)::text FROM public.get_pl_ranged(tP, d, d)), '20');
  ok := ok || 'c1: cash out 1000 once, interest 20 on P&L once, GL Cr cash 1000 / Dr loan 980 / Dr interest 20'::text;

  -- c2
  res := public.pay_loan_emi(k1, 'LN' || tag, 'BK' || tag, 1000, d, 'BANK');
  PERFORM pg_temp.eqt('c2 replay', format('%s/%s/%s', res->>'replay', res->>'amount', res->>'interest'), 'true/1000/20');
  PERFORM pg_temp.eqt('c2 still one payment', (SELECT count(*)::text FROM public.account_transactions WHERE tenant_id = tP), '1');
  PERFORM pg_temp.eqt('c2 still one interest', (SELECT count(*)::text FROM public.expenses WHERE tenant_id = tP), '1');
  ok := ok || 'c2: retry with the same key pays nothing twice'::text;

  -- c3
  res := public.pay_loan_emi(k2, 'LN' || tag, 'CS' || tag, NULL, d + 30, 'CASH');
  PERFORM pg_temp.eqt('c3 figures', format('%s/%s/%s', res->>'amount', res->>'interest', res->>'principal'), '1000/18/982');
  PERFORM pg_temp.eqt('c3 GL cash', pg_temp.gl(tP, '1000', 'C')::text, '2000');
  PERFORM pg_temp.eqt('c3 GL loan', pg_temp.gl(tP, '2300', 'N')::text, '1962');
  ok := ok || 'c3: second EMI, interest on 9020 = 18'::text;

  -- c4
  r := pg_temp.try_sql(format($$INSERT INTO public.account_transactions (id, tenant_id, account_id, date, direction, amount, ref_type, ref_id) VALUES ('X1%s', %L, %L, %L, 'OUT', 500, 'LOAN_EMI', %L)$$, tag, tP, 'BK' || tag, d, 'LN' || tag));
  PERFORM pg_temp.eqt('c4 direct EMI row', r, 'LOAN_EMI_ONLY_BY_PAYMENT');
  r := pg_temp.try_sql(format($$INSERT INTO public.expenses (id, tenant_id, amount, category, date, payment_method) VALUES ('X2%s', %L, 5, 'Interest', %L, 'LOAN_EMI')$$, tag, tP, d));
  PERFORM pg_temp.eqt('c4 direct LOAN_EMI expense', r, 'LOAN_EMI_ONLY_BY_PAYMENT');
  r := pg_temp.try_sql(format($$UPDATE public.expenses SET payment_method = 'BANK' WHERE id = %L$$, 'EXP-EMI-' || k1));
  PERFORM pg_temp.eqt('c4 interest switched to bank', r, 'LOAN_EMI_METHOD_FIXED');
  r := pg_temp.try_sql(format($$UPDATE public.expenses SET payment_method = 'LOAN_EMI' WHERE id IN (SELECT id FROM public.expenses WHERE tenant_id = %L LIMIT 0)$$, tP));
  PERFORM pg_temp.eqt('c4 noop', r, NULL);
  UPDATE public.expenses SET amount = 25 WHERE id = 'EXP-EMI-' || k1;
  PERFORM pg_temp.eqt('c4 interest edit re-posts', pg_temp.gl(tP, '5200', 'N')::text, '43');
  PERFORM pg_temp.eqt('c4 interest edit pays nothing', (SELECT count(*)::text FROM public.account_transactions WHERE tenant_id = tP AND ref_type = 'EXPENSE'), '0');
  PERFORM pg_temp.eqt('c4 cash unchanged', pg_temp.gl(tP, '1000', 'C')::text, '2000');
  ok := ok || 'c4: only the server writes loan payments; interest stays off cash'::text;

  -- c5
  r := pg_temp.try_sql(format($$SELECT public.pay_loan_emi('k5a%saaaa', %L, %L, 100, %L)$$, tag, 'LN' || tag, 'LN' || tag, d));
  PERFORM pg_temp.eqt('c5 from the loan itself', r, 'EMI_FROM_ACCOUNT');
  r := pg_temp.try_sql(format($$SELECT public.pay_loan_emi('k5b%saaaa', %L, %L, 100, %L)$$, tag, 'LN' || tag, 'BQ' || tag, d));
  PERFORM pg_temp.eqt('c5 from another shop', r, 'EMI_FROM_ACCOUNT');
  r := pg_temp.try_sql(format($$SELECT public.pay_loan_emi('k5c%saaaa', %L, %L, 100, %L)$$, tag, 'LQ' || tag, 'BK' || tag, d));
  PERFORM pg_temp.eqt('c5 another shop loan', r, 'EMI_LOAN_NOT_FOUND');
  r := pg_temp.try_sql(format($$SELECT public.pay_loan_emi('bad key!', %L, %L, 100, %L)$$, 'LN' || tag, 'BK' || tag, d));
  PERFORM pg_temp.eqt('c5 bad key', r, 'EMI_NO_KEY');
  r := pg_temp.try_sql(format($$SELECT public.pay_loan_emi('k5d%saaaa', %L, %L, 100, NULL)$$, tag, 'LN' || tag, 'BK' || tag));
  PERFORM pg_temp.eqt('c5 no date', r, 'EMI_DATE');
  PERFORM pg_temp.as_user(uQ);
  r := pg_temp.try_sql(format($$SELECT public.pay_loan_emi(%L, %L, %L, 1000, %L)$$, k1, 'LN' || tag, 'BK' || tag, d));
  PERFORM pg_temp.eqt('c5 another shop replaying our key', r, 'Access denied');
  PERFORM pg_temp.as_user(uP);
  ok := ok || 'c5: wrong accounts, other shops, bad key and no date refused'::text;

  -- c6
  PERFORM set_config('app.restoring', 'on', true);
  INSERT INTO public.account_transactions (id, tenant_id, account_id, date, direction, amount, ref_type, ref_id)
  VALUES ('R1' || tag, tP, 'BK' || tag, d, 'OUT', 700, 'LOAN_EMI', 'LN' || tag);
  PERFORM set_config('app.restoring', '', true);
  PERFORM pg_temp.eqt('c6 restore: no journal', (SELECT count(*)::text FROM public.gl_journals WHERE tenant_id = tP AND reference_id = 'R1' || tag), '0');
  DELETE FROM public.account_transactions WHERE id = 'R1' || tag;
  ok := ok || 'c6: restore stands aside'::text;

  -- c7
  DELETE FROM public.expenses WHERE id = 'EXP-EMI-' || k1;
  PERFORM pg_temp.eqt('c7 soft deleted', (SELECT (deleted_at IS NOT NULL)::text FROM public.expenses WHERE id = 'EXP-EMI-' || k1), 'true');
  PERFORM pg_temp.eqt('c7 its journal gone', pg_temp.gl(tP, '5200', 'N')::text, '18');
  PERFORM pg_temp.eqt('c7 nothing paid', (SELECT count(*)::text FROM public.account_transactions WHERE tenant_id = tP AND ref_type = 'EXPENSE'), '0');
  ok := ok || 'c7: deleting the interest drops only its journal'::text;

  PERFORM pg_temp.as_user(NULL);
  RAISE EXCEPTION 'ALL OK (rolled back): %', array_to_string(ok, ' | ');
END
$t$;
