-- ==============================================================
-- "Plan ended" lock: the loan EMI door opens by marker (20270222)
-- ==============================================================
-- One DO block ending in RAISE EXCEPTION: always rolls back (the switch is
-- turned on inside this transaction only). DEV only; needs 20270220 and
-- 20270222. Writes are sent as LIVE (x-live-write: 1): not open = refused.
--
--   m1  pay_loan_emi on a locked shop goes through
--   m2  reverse_loan_emi (it deletes) goes through
--   m3  the marker opens nothing on a plain table request; the RPC path
--       opens nothing without the marker; other tables stay locked
--   m4  a direct EMI row is refused; a look-alike interest expense is no
--       longer open by its content
--   t1  nothing open was flagged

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
  PERFORM set_config('request.jwt.claims', json_build_object('sub', p_user, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', p_user::text, true);
  PERFORM set_config('request.jwt.claim.role', 'authenticated', true);
END $$;

CREATE OR REPLACE FUNCTION pg_temp.req(p_path text, p_headers text) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.path', COALESCE(p_path, ''), true);
  PERFORM set_config('request.headers', COALESCE(p_headers, '{}'), true);
  -- each simulated request is its own transaction for the guard's caches
  PERFORM public.plan_lock_cache_clear();
  PERFORM set_config('app.plan_lock_open', '', true);
END $$;

CREATE OR REPLACE FUNCTION pg_temp.try_sql(p_sql text) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE v_msg text; v_state text;
BEGIN
  EXECUTE p_sql;
  RETURN NULL;
EXCEPTION WHEN others THEN
  GET STACKED DIAGNOSTICS v_msg = MESSAGE_TEXT, v_state = RETURNED_SQLSTATE;
  RETURN v_state || ' ' || v_msg;
END $$;

CREATE OR REPLACE FUNCTION pg_temp.refused(p_label text, p_r text) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  IF p_r IS NULL OR p_r NOT LIKE '23514 PLAN_ENDED:%' THEN
    RAISE EXCEPTION 'FAIL % should be refused PLAN_ENDED, got %', p_label, p_r;
  END IF;
END $$;


DO $t$
DECLARE
  tag text := substr(md5(gen_random_uuid()::text), 1, 8);
  tP  uuid := gen_random_uuid();  uP uuid := gen_random_uuid();
  d   date := (now() AT TIME ZONE 'Asia/Kolkata')::date;
  k1  text := 'm1' || tag || 'aaaa';
  res jsonb;
  r   text;
  ok  text[] := '{}';
BEGIN
  INSERT INTO public.tenants (id, name, slug, plan, status, plan_paid_until) VALUES
    (tP, 'emi door ' || tag, 'emi-door-' || tag, 'PRO', 'ACTIVE', now() - interval '60 days');
  PERFORM set_config('app.restoring', 'on', true);
  INSERT INTO public.users (id, name, tenant_id, roles, status) VALUES (uP::text, 'owner', tP, ARRAY['OWNER'], 'ACTIVE');
  INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance) VALUES ('BK' || tag, tP, 'Bank', 'BANK', 10000);
  INSERT INTO public.accounts (id, tenant_id, name, type, loan_principal, loan_rate, loan_tenure_months, loan_emi) VALUES
    ('LN' || tag, tP, 'Van loan', 'LOAN', 10000, 2.4, 10, 1000);
  PERFORM set_config('app.restoring', '', true);
  UPDATE public._platform_switches SET enabled = true WHERE key = 'plan_ended_lock';
  PERFORM pg_temp.as_user(uP);
  PERFORM public.plan_lock_cache_clear();
  PERFORM pg_temp.eqt('shop locked', public.shop_plan_locked(tP)::text, 'true');
  PERFORM pg_temp.eqt('row-content helper gone', (to_regprocedure('public._plan_lock_open_insert(text,jsonb)') IS NULL)::text, 'true');

  -- m1: pay_loan_emi on a locked shop, live
  PERFORM pg_temp.req('rpc/pay_loan_emi', '{"x-live-write":"1"}');
  res := public.pay_loan_emi(k1, 'LN' || tag, 'BK' || tag, 1000, d, 'BANK');
  PERFORM pg_temp.eqt('m1 paid', format('%s/%s/%s', res->>'amount', res->>'interest', res->>'replay'), '1000/20/false');
  ok := ok || 'm1: pay_loan_emi is open on a locked shop'::text;

  -- m2: reverse_loan_emi (deletes) is open too
  PERFORM pg_temp.req('rpc/reverse_loan_emi', '{"x-live-write":"1"}');
  res := public.reverse_loan_emi('u1' || tag || 'aaaa', 'ATX-EMI-' || k1);
  PERFORM pg_temp.eqt('m2 undone', format('%s/%s', res->>'replay', res->>'amount'), 'false/1000');
  PERFORM pg_temp.eqt('m2 rows gone', (SELECT count(*)::text FROM public.account_transactions WHERE tenant_id = tP), '0');
  ok := ok || 'm2: reverse_loan_emi is open on a locked shop'::text;

  -- m3: the marker opens nothing outside the two functions' requests
  PERFORM pg_temp.req('account_transactions', '{"x-live-write":"1"}');
  PERFORM set_config('app.loan_emi', 'on', true);
  r := pg_temp.try_sql(format('INSERT INTO public.account_transactions (id, tenant_id, account_id, date, direction, amount, ref_type) VALUES (%L, %L, %L, current_date, %L, 10, %L)',
                              'AG' || tag, tP, 'BK' || tag, 'OUT', 'TRANSFER'));
  PERFORM pg_temp.refused('m3 marker on a plain table request', r);
  PERFORM set_config('app.loan_emi', '', true);
  PERFORM pg_temp.req('rpc/pay_loan_emi', '{"x-live-write":"1"}');
  r := pg_temp.try_sql(format('INSERT INTO public.account_transactions (id, tenant_id, account_id, date, direction, amount, ref_type) VALUES (%L, %L, %L, current_date, %L, 10, %L)',
                              'AH' || tag, tP, 'BK' || tag, 'OUT', 'TRANSFER'));
  PERFORM pg_temp.refused('m3 the RPC path without the marker', r);
  PERFORM pg_temp.req('rpc/pay_loan_emi', '{"x-live-write":"1"}');
  PERFORM set_config('app.loan_emi', 'on', true);
  r := pg_temp.try_sql(format('INSERT INTO public.clients (id, tenant_id, name) VALUES (%L, %L, %L)', 'CL' || tag, tP, 'New client'));
  PERFORM set_config('app.loan_emi', '', true);
  PERFORM pg_temp.refused('m3 another table under the marker', r);
  ok := ok || 'm3: the marker opens only account_transactions/expenses inside rpc/pay_loan_emi or rpc/reverse_loan_emi'::text;

  -- m4: an EMI row straight from a client is still refused
  PERFORM pg_temp.req('account_transactions', '{"x-live-write":"1"}');
  r := pg_temp.try_sql(format('INSERT INTO public.account_transactions (id, tenant_id, account_id, date, direction, amount, ref_type, ref_id, note) VALUES (%L, %L, %L, current_date, %L, 1000, %L, %L, %L)',
                              'AE' || tag, tP, 'BK' || tag, 'OUT', 'LOAN_EMI', 'LN' || tag, 'Loan payment · Van loan (int ₹20 + prin ₹980)'));
  IF r IS NULL THEN RAISE EXCEPTION 'FAIL m4 a direct EMI row went in'; END IF;
  PERFORM pg_temp.req('expenses', '{"x-live-write":"1"}');
  r := pg_temp.try_sql(format('INSERT INTO public.expenses (id, tenant_id, note, amount, category, date) VALUES (%L, %L, %L, 20, %L, current_date)',
                              'EX' || tag, tP, 'Loan interest · Van loan', 'Interest'));
  PERFORM pg_temp.refused('m4 an interest-looking expense is no longer open by content', r);
  ok := ok || 'm4: direct EMI rows and look-alike interest stay locked'::text;

  -- t1
  PERFORM pg_temp.eqt('t1 nothing flagged', (SELECT count(*)::text FROM public.plan_limit_overages WHERE tenant_id = tP), '0');
  ok := ok || 't1: nothing open was flagged'::text;

  RAISE EXCEPTION 'ALL OK (rolled back): %', array_to_string(ok, ' | ');
END $t$;
