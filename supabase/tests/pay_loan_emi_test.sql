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
--   c4  the rows are read-only: a direct EMI row, a direct LOAN_EMI
--       expense, a lowercase 'loan_emi', an ATX-EMI-* id, editing or
--       deleting (or soft deleting) the EMI row or its interest: all refused
--   c5  refusals: paying from the loan itself, from another shop's account,
--       another shop's loan, a bad key, no date, another shop's key
--   c6  a shop restore stands aside; an old-style (unposted) row is not
--       posted, and is read-only too (edit, date move, delete refused)
--   c7  who may pay: STAFF with no stored permission, an off login, a
--       Custom login with only accounts.edit refused; daybook.edit allowed
--   c8  dates and modes: before the last EMI, two days ahead, an unknown
--       mode refused; lowercase 'upi' is UPI
--   c9  reverse_loan_emi: not the latest refused; the latest undone with
--       both rows and journals; GL, cash book and P&L back exactly; same
--       key replays; the undone key cannot pay again; STAFF refused;
--       an old-style row cannot be undone here
--   c10 a shop restore can wipe and put back EMI rows
--   c11 a loan with payments cannot be deleted, hard or soft; its other
--       columns still edit; a loan with no payments can still be deleted
--   c12 real restore (restore_begin / restore_stage / restore_apply):
--       a new-format file puts loan_emi_reversals back exactly; a file from
--       before 20270220 (no loan_emi_reversals) is refused for a shop that
--       has reversals and restores a shop that has none; backup_status agrees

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
  uS uuid := gen_random_uuid(); uC uuid := gen_random_uuid(); uX uuid := gen_random_uuid();
  uA uuid := gen_random_uuid();
  job uuid;
  rr record;
  n int;
  rj jsonb;
  d  date := DATE '2026-12-10';
  k1 text := 'k1' || tag || 'aaaa';
  k2 text := 'k2' || tag || 'bbbb';
  k3 text := 'k3' || tag || 'cccc';
  res jsonb;
  r text;
  ok text[] := '{}';
  snap text;
BEGIN
  INSERT INTO public.tenants (id, name, slug, plan, status, plan_paid_until) VALUES
    (tP, 'emi test ' || tag, 'emi-p-' || tag, 'PRO', 'ACTIVE', now() + interval '60 days'),
    (tQ, 'emi other ' || tag, 'emi-q-' || tag, 'PRO', 'ACTIVE', now() + interval '60 days');
  PERFORM pg_temp.eqt('new shop gets 2300', (public.gl_account_id(tP, '2300') IS NOT NULL)::text, 'true');
  PERFORM set_config('app.restoring', 'on', true);
  INSERT INTO public.users (id, name, tenant_id, roles, status, permissions) VALUES
    (uP::text, 'owner', tP, ARRAY['OWNER'], 'ACTIVE', '{}'),
    (uQ::text, 'other', tQ, ARRAY['OWNER'], 'ACTIVE', '{}'),
    (uS::text, 'staff', tP, ARRAY['STAFF'], 'ACTIVE', '{}'),
    (uC::text, 'custom', tP, ARRAY['CUSTOM'], 'ACTIVE', '{"daybook": {"view": true, "edit": true}}'),
    (uA::text, 'custom accounts', tP, ARRAY['CUSTOM'], 'ACTIVE', '{"accounts": {"view": true, "edit": true}}'),
    (uX::text, 'off owner', tP, ARRAY['OWNER'], 'INACTIVE', '{}');
  INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance) VALUES
    ('BK' || tag, tP, 'Bank', 'BANK', 10000), ('CS' || tag, tP, 'Cash', 'CASH', 0),
    ('BQ' || tag, tQ, 'Other bank', 'BANK', 0);
  INSERT INTO public.accounts (id, tenant_id, name, type, loan_principal, loan_rate, loan_tenure_months, loan_emi, loan_start) VALUES
    ('LN' || tag, tP, 'Van loan', 'LOAN', 10000, 2.4, 10, 1000, d - 30),
    ('LM' || tag, tP, 'Unused loan', 'LOAN', 2000, 12, 2, 1000, d - 30),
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
  res := public.pay_loan_emi(k2, 'LN' || tag, 'CS' || tag, NULL, d + 5, 'CASH');
  PERFORM pg_temp.eqt('c3 figures', format('%s/%s/%s', res->>'amount', res->>'interest', res->>'principal'), '1000/18/982');
  PERFORM pg_temp.eqt('c3 GL cash', pg_temp.gl(tP, '1000', 'C')::text, '2000');
  PERFORM pg_temp.eqt('c3 GL loan', pg_temp.gl(tP, '2300', 'N')::text, '1962');
  ok := ok || 'c3: second EMI, interest on 9020 = 18'::text;

  -- c4
  r := pg_temp.try_sql(format($$INSERT INTO public.account_transactions (id, tenant_id, account_id, date, direction, amount, ref_type, ref_id) VALUES ('X1%s', %L, %L, %L, 'OUT', 500, 'LOAN_EMI', %L)$$, tag, tP, 'BK' || tag, d, 'LN' || tag));
  PERFORM pg_temp.eqt('c4 direct EMI row', r, 'LOAN_EMI_ONLY_BY_PAYMENT');
  r := pg_temp.try_sql(format($$INSERT INTO public.account_transactions (id, tenant_id, account_id, date, direction, amount, ref_type, ref_id) VALUES ('X3%s', %L, %L, %L, 'OUT', 500, 'loan_emi', %L)$$, tag, tP, 'BK' || tag, d, 'LN' || tag));
  PERFORM pg_temp.eqt('c4 lowercase loan_emi', r, 'LOAN_EMI_SPELLING');
  r := pg_temp.try_sql(format($$INSERT INTO public.account_transactions (id, tenant_id, account_id, date, direction, amount, ref_type, ref_id) VALUES ('ATX-EMI-x%s', %L, %L, %L, 'OUT', 5, 'MANUAL', NULL)$$, tag, tP, 'BK' || tag, d));
  PERFORM pg_temp.eqt('c4 ATX-EMI id reserved', r, 'LOAN_EMI_ONLY_BY_PAYMENT');
  r := pg_temp.try_sql(format($$INSERT INTO public.expenses (id, tenant_id, amount, category, date, payment_method) VALUES ('X2%s', %L, 5, 'Interest', %L, 'LOAN_EMI')$$, tag, tP, d));
  PERFORM pg_temp.eqt('c4 direct LOAN_EMI expense', r, 'LOAN_EMI_ONLY_BY_PAYMENT');
  r := pg_temp.try_sql(format($$INSERT INTO public.expenses (id, tenant_id, amount, category, date, payment_method) VALUES ('X4%s', %L, 5, 'Interest', %L, 'Loan_Emi')$$, tag, tP, d));
  PERFORM pg_temp.eqt('c4 mixed-case expense method', r, 'LOAN_EMI_SPELLING');
  r := pg_temp.try_sql(format($$UPDATE public.expenses SET payment_method = 'BANK' WHERE id = %L$$, 'EXP-EMI-' || k1));
  PERFORM pg_temp.eqt('c4 interest switched to bank', r, 'LOAN_EMI_READ_ONLY');
  r := pg_temp.try_sql(format($$UPDATE public.expenses SET amount = 25 WHERE id = %L$$, 'EXP-EMI-' || k1));
  PERFORM pg_temp.eqt('c4 interest amount edit', r, 'LOAN_EMI_READ_ONLY');
  r := pg_temp.try_sql(format($$DELETE FROM public.expenses WHERE id = %L$$, 'EXP-EMI-' || k1));
  PERFORM pg_temp.eqt('c4 interest delete (soft)', r, 'LOAN_EMI_READ_ONLY');
  r := pg_temp.try_sql(format($$UPDATE public.expenses SET deleted_at = now() WHERE id = %L$$, 'EXP-EMI-' || k1));
  PERFORM pg_temp.eqt('c4 interest soft delete by hand', r, 'LOAN_EMI_READ_ONLY');
  r := pg_temp.try_sql(format($$UPDATE public.account_transactions SET amount = 1 WHERE id = %L$$, 'ATX-EMI-' || k1));
  PERFORM pg_temp.eqt('c4 EMI row edit', r, 'LOAN_EMI_READ_ONLY');
  r := pg_temp.try_sql(format($$UPDATE public.account_transactions SET ref_type = 'MANUAL' WHERE id = %L$$, 'ATX-EMI-' || k1));
  PERFORM pg_temp.eqt('c4 EMI row re-typed', r, 'LOAN_EMI_READ_ONLY');
  r := pg_temp.try_sql(format($$DELETE FROM public.account_transactions WHERE id = %L$$, 'ATX-EMI-' || k1));
  PERFORM pg_temp.eqt('c4 EMI row delete', r, 'LOAN_EMI_READ_ONLY');
  PERFORM pg_temp.eqt('c4 GL untouched', format('%s/%s/%s', pg_temp.gl(tP, '1000', 'C'), pg_temp.gl(tP, '2300', 'N'), pg_temp.gl(tP, '5200', 'N')), '2000/1962/38');
  ok := ok || 'c4: EMI rows and interest are read-only; LOAN_EMI only by the server, exact spelling'::text;

  -- c5
  r := pg_temp.try_sql(format($$SELECT public.pay_loan_emi('k5a%saaaa', %L, %L, 100, %L)$$, tag, 'LN' || tag, 'LN' || tag, d + 5));
  PERFORM pg_temp.eqt('c5 from the loan itself', r, 'EMI_FROM_ACCOUNT');
  r := pg_temp.try_sql(format($$SELECT public.pay_loan_emi('k5b%saaaa', %L, %L, 100, %L)$$, tag, 'LN' || tag, 'BQ' || tag, d + 5));
  PERFORM pg_temp.eqt('c5 from another shop', r, 'EMI_FROM_ACCOUNT');
  r := pg_temp.try_sql(format($$SELECT public.pay_loan_emi('k5c%saaaa', %L, %L, 100, %L)$$, tag, 'LQ' || tag, 'BK' || tag, d + 5));
  PERFORM pg_temp.eqt('c5 another shop loan', r, 'EMI_LOAN_NOT_FOUND');
  r := pg_temp.try_sql(format($$SELECT public.pay_loan_emi('bad key!', %L, %L, 100, %L)$$, 'LN' || tag, 'BK' || tag, d + 5));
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
  VALUES ('R1' || tag, tP, 'BK' || tag, d - 40, 'OUT', 700, 'LOAN_EMI', 'LQ' || tag);
  PERFORM set_config('app.restoring', '', true);
  PERFORM pg_temp.eqt('c6 restore: no journal', (SELECT count(*)::text FROM public.gl_journals WHERE tenant_id = tP AND reference_id = 'R1' || tag), '0');
  r := pg_temp.try_sql(format($$UPDATE public.account_transactions SET note = 'old payment' WHERE id = %L$$, 'R1' || tag));
  PERFORM pg_temp.eqt('c6 old row note edit', r, 'LOAN_EMI_READ_ONLY');
  r := pg_temp.try_sql(format($$UPDATE public.account_transactions SET date = date + 90 WHERE id = %L$$, 'R1' || tag));
  PERFORM pg_temp.eqt('c6 old row date move', r, 'LOAN_EMI_READ_ONLY');
  r := pg_temp.try_sql(format($$DELETE FROM public.account_transactions WHERE id = %L$$, 'R1' || tag));
  PERFORM pg_temp.eqt('c6 old row delete', r, 'LOAN_EMI_READ_ONLY');
  PERFORM pg_temp.eqt('c6 old row still posts nothing', (SELECT count(*)::text FROM public.gl_journals WHERE tenant_id = tP AND reference_id = 'R1' || tag), '0');
  PERFORM set_config('app.restoring', 'on', true);
  DELETE FROM public.account_transactions WHERE id = 'R1' || tag;
  PERFORM set_config('app.restoring', '', true);
  ok := ok || 'c6: restore stands aside; an old-style row is not posted and is read-only (edit, date, delete)'::text;

  -- c7
  PERFORM pg_temp.as_user(uS);
  r := pg_temp.try_sql(format($$SELECT public.pay_loan_emi('k7a%saaaa', %L, %L, 100, %L)$$, tag, 'LN' || tag, 'BK' || tag, d + 5));
  PERFORM pg_temp.eqt('c7 STAFF refused', r, 'EMI_NOT_ALLOWED');
  PERFORM pg_temp.as_user(uX);
  r := pg_temp.try_sql(format($$SELECT public.pay_loan_emi('k7b%saaaa', %L, %L, 100, %L)$$, tag, 'LN' || tag, 'BK' || tag, d + 5));
  PERFORM pg_temp.eqt('c7 off login refused', r, 'EMI_NOT_ALLOWED');
  PERFORM pg_temp.as_user(uA);
  r := pg_temp.try_sql(format($$SELECT public.pay_loan_emi('k7c%saaaa', %L, %L, 100, %L)$$, tag, 'LN' || tag, 'BK' || tag, d + 5));
  PERFORM pg_temp.eqt('c7 custom with only accounts.edit refused', r, 'EMI_NOT_ALLOWED');
  PERFORM pg_temp.as_user(uC);
  res := public.pay_loan_emi(k3, 'LN' || tag, 'BK' || tag, 500, d + 6, 'upi');
  PERFORM pg_temp.eqt('c7 custom with daybook.edit pays', format('%s/%s', res->>'amount', res->>'replay'), '500/false');
  PERFORM pg_temp.eqt('c8 lowercase upi is UPI', (SELECT mode FROM public.account_transactions WHERE id = 'ATX-EMI-' || k3), 'UPI');
  PERFORM pg_temp.as_user(uP);
  ok := ok || 'c7: STAFF, off login, Custom with only accounts.edit refused; Custom with daybook.edit allowed'::text;

  -- c8
  r := pg_temp.try_sql(format($$SELECT public.pay_loan_emi('k8a%saaaa', %L, %L, 100, %L)$$, tag, 'LN' || tag, 'BK' || tag, d + 5));
  PERFORM pg_temp.eqt('c8 before the last EMI', r, 'EMI_DATE_BEFORE_LAST');
  r := pg_temp.try_sql(format($$SELECT public.pay_loan_emi('k8b%saaaa', %L, %L, 100, %L)$$, tag, 'LN' || tag, 'BK' || tag, (now() AT TIME ZONE 'Asia/Kolkata')::date + 2));
  PERFORM pg_temp.eqt('c8 two days ahead', r, 'EMI_DATE_FUTURE');
  r := pg_temp.try_sql(format($$SELECT public.pay_loan_emi('k8c%saaaa', %L, %L, 100, %L, 'CHEQUE')$$, tag, 'LN' || tag, 'BK' || tag, d + 6));
  PERFORM pg_temp.eqt('c8 unknown mode', r, 'EMI_MODE');
  ok := ok || 'c8: date before last EMI, two days ahead, unknown mode refused; upi -> UPI'::text;

  -- c9: k3 (500, interest on 8038 = 16) is the latest
  snap := format('%s/%s/%s/%s/%s', pg_temp.gl(tP, '1000', 'C'), pg_temp.gl(tP, '2300', 'N'), pg_temp.gl(tP, '5200', 'N'),
                 (SELECT sum(amount) FROM public.account_transactions WHERE tenant_id = tP),
                 (SELECT trim_scale(expenses) FROM public.get_pl_ranged(tP, d, d + 6)));
  PERFORM pg_temp.eqt('c9 before', snap, '2500/2446/54/2500/54');
  r := pg_temp.try_sql(format($$SELECT public.reverse_loan_emi('u1%saaaa', %L)$$, tag, 'ATX-EMI-' || k2));
  PERFORM pg_temp.eqt('c9 not the latest', r, 'EMI_NOT_LATEST');
  PERFORM pg_temp.as_user(uS);
  r := pg_temp.try_sql(format($$SELECT public.reverse_loan_emi('u2%saaaa', %L)$$, tag, 'ATX-EMI-' || k3));
  PERFORM pg_temp.eqt('c9 STAFF refused', r, 'EMI_NOT_ALLOWED');
  PERFORM pg_temp.as_user(uP);
  res := public.reverse_loan_emi('u3' || tag || 'aaaa', 'ATX-EMI-' || k3);
  PERFORM pg_temp.eqt('c9 undone', format('%s/%s/%s', res->>'replay', res->>'amount', res->>'interest'), 'false/500/16');
  PERFORM pg_temp.eqt('c9 EMI row gone', (SELECT count(*)::text FROM public.account_transactions WHERE id = 'ATX-EMI-' || k3), '0');
  PERFORM pg_temp.eqt('c9 interest gone', (SELECT count(*)::text FROM public.expenses WHERE id = 'EXP-EMI-' || k3 AND deleted_at IS NULL), '0');
  PERFORM pg_temp.eqt('c9 journals gone', (SELECT count(*)::text FROM public.gl_journals WHERE tenant_id = tP AND reference_id IN ('ATX-EMI-' || k3, 'EXP-EMI-' || k3)), '0');
  snap := format('%s/%s/%s/%s/%s', pg_temp.gl(tP, '1000', 'C'), pg_temp.gl(tP, '2300', 'N'), pg_temp.gl(tP, '5200', 'N'),
                 (SELECT sum(amount) FROM public.account_transactions WHERE tenant_id = tP),
                 (SELECT trim_scale(expenses) FROM public.get_pl_ranged(tP, d, d + 6)));
  PERFORM pg_temp.eqt('c9 back exactly to after c3', snap, '2000/1962/38/2000/38');
  res := public.reverse_loan_emi('u3' || tag || 'aaaa', 'ATX-EMI-' || k3);
  PERFORM pg_temp.eqt('c9 same key replays', format('%s/%s', res->>'replay', res->>'amount'), 'true/500');
  r := pg_temp.try_sql(format($$SELECT public.pay_loan_emi(%L, %L, %L, 500, %L)$$, k3, 'LN' || tag, 'BK' || tag, d + 6));
  PERFORM pg_temp.eqt('c9 undone key cannot pay again', r, 'EMI_UNDONE');
  r := pg_temp.try_sql(format($$SELECT public.reverse_loan_emi('u4%saaaa', %L)$$, tag, 'ATX-EMI-' || k3));
  PERFORM pg_temp.eqt('c9 undone again with a new key', r, NULL);
  PERFORM set_config('app.restoring', 'on', true);
  INSERT INTO public.account_transactions (id, tenant_id, account_id, date, direction, amount, ref_type, ref_id, created_at)
  VALUES ('R2' || tag, tP, 'BK' || tag, d + 7, 'OUT', 300, 'LOAN_EMI', 'LN' || tag, now());
  PERFORM set_config('app.restoring', '', true);
  r := pg_temp.try_sql(format($$SELECT public.reverse_loan_emi('u5%saaaa', %L)$$, tag, 'R2' || tag));
  PERFORM pg_temp.eqt('c9 old-style row', r, 'EMI_NOT_FOUND');
  PERFORM set_config('app.restoring', 'on', true);
  DELETE FROM public.account_transactions WHERE id = 'R2' || tag;
  PERFORM set_config('app.restoring', '', true);
  res := public.reverse_loan_emi('u6' || tag || 'aaaa', 'ATX-EMI-' || k2);
  res := public.pay_loan_emi('k9' || tag || 'dddd', 'LN' || tag, 'CS' || tag, NULL, d + 5, 'CASH');
  PERFORM pg_temp.eqt('c9 replay true after undo: same split as before', format('%s/%s', res->>'interest', res->>'principal'), '18/982');
  PERFORM pg_temp.eqt('c9 balanced', (SELECT count(*)::text FROM (SELECT journal_id FROM public.gl_lines WHERE tenant_id = tP GROUP BY 1 HAVING sum(debit) <> sum(credit)) x), '0');
  ok := ok || 'c9: undo latest only, both rows and journals, exact; replay; undone key dead; old rows not here'::text;

  -- c11
  r := pg_temp.try_sql(format($$DELETE FROM public.accounts WHERE id = %L$$, 'LN' || tag));
  PERFORM pg_temp.eqt('c11 loan with payments: hard delete', r, 'LOAN_HAS_PAYMENTS');
  BEGIN
    DELETE FROM public.accounts WHERE id = 'LN' || tag;
    r := NULL;
  EXCEPTION WHEN others THEN
    GET STACKED DIAGNOSTICS r = MESSAGE_TEXT;
  END;
  PERFORM pg_temp.eqt('c11 the sentence', r, 'This loan has payments. Undo them first, or keep the loan.');
  PERFORM pg_temp.eqt('c11 loan still there', (SELECT count(*)::text FROM public.accounts WHERE id = 'LN' || tag), '1');
  BEGIN
    UPDATE public.accounts SET deleted_at = now() WHERE id = 'LN' || tag;
    r := NULL;
  EXCEPTION WHEN others THEN
    GET STACKED DIAGNOSTICS r = MESSAGE_TEXT;
  END;
  PERFORM pg_temp.eqt('c11 loan with payments: soft delete, the sentence', r, 'This loan has payments. Undo them first, or keep the loan.');
  PERFORM pg_temp.eqt('c11 still live', (SELECT (deleted_at IS NULL)::text FROM public.accounts WHERE id = 'LN' || tag), 'true');
  UPDATE public.accounts SET name = 'Van loan' WHERE id = 'LN' || tag;
  UPDATE public.accounts SET deleted_at = NULL WHERE id = 'LN' || tag;
  ok := ok || 'c11: rename and a no-op deleted_at write still pass'::text;
  UPDATE public.accounts SET deleted_at = now() WHERE id = 'LM' || tag;
  PERFORM pg_temp.eqt('c11 unused loan soft-deletes', (SELECT (deleted_at IS NOT NULL)::text FROM public.accounts WHERE id = 'LM' || tag), 'true');
  DELETE FROM public.accounts WHERE id = 'LM' || tag;
  PERFORM pg_temp.eqt('c11 loan without payments deleted', (SELECT count(*)::text FROM public.accounts WHERE id = 'LM' || tag), '0');
  ok := ok || 'c11: a loan with payments is not deleted, hard or soft (same sentence); an unused loan soft- and hard-deletes'::text;

  -- c12: real restore. Restore leaves app.restoring on for the transaction,
  -- so this is the last case that writes through the functions.
  PERFORM pg_temp.eqt('c12 a shop table', (SELECT count(*)::text FROM public.shop_backup_tables() WHERE table_name = 'loan_emi_reversals'), '1');
  PERFORM pg_temp.eqt('c12 optional', ('loan_emi_reversals' = ANY (public._restore_optional_tables()))::text, 'true');
  SELECT count(*) INTO n FROM public.loan_emi_reversals WHERE tenant_id = tP;
  PERFORM pg_temp.eqt('c12 shop P has reversals', (n > 0)::text, 'true');
  snap := (SELECT md5(string_agg(to_jsonb(x)::text, '|' ORDER BY x.key)) FROM public.loan_emi_reversals x WHERE x.tenant_id = tP);
  -- new-format file of shop P
  job := public.restore_begin(tP, '{"source":"pay_loan_emi_test"}');
  FOR rr IN SELECT * FROM public.shop_backup_tables() LOOP
    PERFORM public.restore_stage(job, rr.table_name, 0, public.export_shop_table(tP, rr.table_name, 0, 5000));
  END LOOP;
  -- after the backup: one more undo (its log row is not in the file)
  res := public.reverse_loan_emi('u7' || tag || 'aaaa', 'ATX-EMI-k9' || tag || 'dddd');
  PERFORM pg_temp.eqt('c12 changed', (SELECT count(*)::text FROM public.loan_emi_reversals WHERE tenant_id = tP), (n + 1)::text);
  rj := public.restore_apply(job);
  PERFORM pg_temp.eqt('c12 new file: reversals back exactly',
    (SELECT md5(string_agg(to_jsonb(x)::text, '|' ORDER BY x.key)) FROM public.loan_emi_reversals x WHERE x.tenant_id = tP), snap);
  PERFORM pg_temp.eqt('c12 new file: restored count', rj->'restored'->>'loan_emi_reversals', n::text);
  PERFORM pg_temp.eqt('c12 new file: EMI row back', (SELECT count(*)::text FROM public.account_transactions WHERE id = 'ATX-EMI-k9' || tag || 'dddd'), '1');
  -- a file from before 20270220 (no loan_emi_reversals), shop P has reversals: refused
  PERFORM pg_temp.eqt('c12 status, shop with reversals',
    (public.backup_status(tP, ARRAY(SELECT table_name FROM public.shop_backup_tables() WHERE table_name <> 'loan_emi_reversals'), 2) -> 'file')::text,
    '{"missing": ["loan_emi_reversals"], "restorable": false}');
  job := public.restore_begin(tP, '{"source":"pay_loan_emi_test:old"}');
  FOR rr IN SELECT * FROM public.shop_backup_tables() WHERE table_name <> 'loan_emi_reversals' LOOP
    PERFORM public.restore_stage(job, rr.table_name, 0, public.export_shop_table(tP, rr.table_name, 0, 5000));
  END LOOP;
  r := pg_temp.try_sql(format('SELECT public.restore_apply(%L::uuid)', job));
  PERFORM pg_temp.eqt('c12 old file, shop with reversals', (position('does not contain loan_emi_reversals' IN r) > 0)::text, 'true');
  -- the same old file shape for shop Q (no reversals): restores
  PERFORM pg_temp.as_user(uQ);
  PERFORM pg_temp.eqt('c12 status, shop without reversals',
    (public.backup_status(tQ, ARRAY(SELECT table_name FROM public.shop_backup_tables() WHERE table_name <> 'loan_emi_reversals'), 2) -> 'file')::text,
    '{"missing": [], "restorable": true}');
  job := public.restore_begin(tQ, '{"source":"pay_loan_emi_test:old-q"}');
  FOR rr IN SELECT * FROM public.shop_backup_tables() WHERE table_name <> 'loan_emi_reversals' LOOP
    PERFORM public.restore_stage(job, rr.table_name, 0, public.export_shop_table(tQ, rr.table_name, 0, 5000));
  END LOOP;
  UPDATE public.accounts SET name = 'changed' WHERE id = 'BQ' || tag;
  r := pg_temp.try_sql(format('SELECT public.restore_apply(%L::uuid)', job));
  PERFORM pg_temp.eqt('c12 old file, shop without reversals', r, NULL);
  PERFORM pg_temp.eqt('c12 old file restored', (SELECT name FROM public.accounts WHERE id = 'BQ' || tag), 'Other bank');
  -- every trigger this migration added stands aside on a restore
  SELECT string_agg(p.proname, ',') INTO r FROM pg_proc p
   WHERE p.proname IN ('_loan_emi_guard', 'gl_post_loan_payments', '_loan_delete_guard')
     AND position('is_restoring()' IN p.prosrc) = 0;
  PERFORM pg_temp.eqt('c12 triggers guarded', r, NULL);
  ok := ok || format('c12: real restore: new file puts %s reversal rows back exactly; old file refused for a shop with reversals, restores one without; backup_status agrees', n);
  PERFORM pg_temp.as_user(uP);

  -- c10
  PERFORM pg_temp.as_user(NULL);
  PERFORM set_config('app.restoring', 'on', true);
  CREATE TEMP TABLE c10_txn ON COMMIT DROP AS SELECT * FROM public.account_transactions WHERE tenant_id = tP;
  CREATE TEMP TABLE c10_exp ON COMMIT DROP AS SELECT * FROM public.expenses WHERE tenant_id = tP;
  DELETE FROM public.account_transactions WHERE tenant_id = tP;
  DELETE FROM public.expenses WHERE tenant_id = tP;
  INSERT INTO public.account_transactions SELECT * FROM c10_txn;
  INSERT INTO public.expenses SELECT * FROM c10_exp;
  PERFORM set_config('app.restoring', '', true);
  PERFORM pg_temp.eqt('c10 restore wiped and put back the EMI rows', (SELECT count(*)::text FROM public.account_transactions WHERE tenant_id = tP AND id LIKE 'ATX-EMI-%'), '2');
  ok := ok || 'c10: a shop restore can wipe and put back EMI rows'::text;

  RAISE EXCEPTION 'ALL OK (rolled back): %', array_to_string(ok, ' | ');
END
$t$;
