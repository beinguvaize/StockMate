-- ==============================================================
-- "Plan ended" lock: settlement that stays open (20270217)
-- ==============================================================
-- One DO block ending in RAISE EXCEPTION: always rolls back (the switch is
-- turned on inside this transaction only). DEV only. Every write below is
-- sent as LIVE (x-live-write: 1), so a write that is not open is REFUSED,
-- and an open one goes through and is not flagged.
--
--   k1  KDS: an existing ticket's status moves along; a new KOT and an item
--       change stay locked
--   s1  route_stops: the driver's outcome (status, visited_at, cash, note) is
--       open; moving the stop to another route or deleting it is not
--   r1  reconcile_vehicle_route carries the open marker and is an open RPC;
--       routes written under it with the marker are allowed, without it not
--   e1  loan EMI: the LOAN_EMI row to a LOAN account and its interest line
--       are open; a LOAN_EMI to a bank account, an Interest expense with no
--       EMI behind it, and a transfer stay locked
--   e2  the EMI door is narrow (Tester 17 Dec): amount 0, paying from the
--       loan itself, paying from another shop's account, a LIKE wildcard in
--       the interest note, a second interest line for one EMI, interest above
--       the EMI or not the EMI's own interest figure: all stay locked
--   t1  nothing above was flagged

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
  tQ  uuid := gen_random_uuid();
  kt  uuid := gen_random_uuid();
  r   text;
  ok  text[] := '{}';
BEGIN
  INSERT INTO public.tenants (id, name, slug, plan, status, plan_paid_until) VALUES
    (tP, 'po ended paid ' || tag, 'po-p-' || tag, 'PRO', 'ACTIVE', now() - interval '60 days');
  PERFORM set_config('app.restoring', 'on', true);
  INSERT INTO public.users (id, name, tenant_id, roles, status) VALUES (uP::text, 'owner', tP, ARRAY['OWNER'], 'ACTIVE');
  INSERT INTO public.kot_tickets (id, tenant_id, ticket_no, items, status) VALUES (kt, tP, 1, '[]', 'NEW');
  INSERT INTO public.routes (id, tenant_id, status, date) VALUES ('RT' || tag, tP, 'IN_TRANSIT', to_char(now(), 'YYYY-MM-DD'));
  INSERT INTO public.routes (id, tenant_id, status, date) VALUES ('RU' || tag, tP, 'IN_TRANSIT', to_char(now(), 'YYYY-MM-DD'));
  INSERT INTO public.route_stops (id, tenant_id, route_id, status) VALUES ('ST' || tag, tP, 'RT' || tag, 'PENDING');
  INSERT INTO public.tenants (id, name, slug, plan, status) VALUES (tQ, 'po other ' || tag, 'po-q-' || tag, 'PRO', 'ACTIVE');
  INSERT INTO public.accounts (id, tenant_id, name, type) VALUES ('LN' || tag, tP, 'Van loan', 'LOAN'), ('BK' || tag, tP, 'Bank', 'BANK'),
    ('LP' || tag, tP, 'Shop_loan', 'LOAN'), ('BQ' || tag, tQ, 'Other bank', 'BANK');
  PERFORM set_config('app.restoring', '', true);
  UPDATE public._platform_switches SET enabled = true WHERE key = 'plan_ended_lock';
  PERFORM pg_temp.as_user(uP);
  PERFORM public.plan_lock_cache_clear();
  PERFORM pg_temp.eqt('shop locked', public.shop_plan_locked(tP)::text, 'true');

  -- k1
  PERFORM pg_temp.req('kot_tickets', '{"x-live-write":"1"}');
  r := pg_temp.try_sql(format('UPDATE public.kot_tickets SET status = %L WHERE id = %L', 'PREPARING', kt));
  PERFORM pg_temp.eqt('k1 KDS bump', r, NULL);
  r := pg_temp.try_sql(format('UPDATE public.kot_tickets SET items = %L::jsonb WHERE id = %L', '[{"n":1}]', kt));
  PERFORM pg_temp.refused('k1 changing the items', r);
  r := pg_temp.try_sql(format('INSERT INTO public.kot_tickets (tenant_id, ticket_no) VALUES (%L, 2)', tP));
  PERFORM pg_temp.refused('k1 a new KOT', r);
  ok := ok || 'k1: KDS status open; items and a new KOT locked'::text;

  -- s1
  PERFORM pg_temp.req('route_stops', '{"x-live-write":"1"}');
  r := pg_temp.try_sql(format('UPDATE public.route_stops SET status = %L, visited_at = now(), cash_collected = 50, notes = %L WHERE id = %L',
                              'DELIVERED', 'ok', 'ST' || tag));
  PERFORM pg_temp.eqt('s1 stop delivered', r, NULL);
  r := pg_temp.try_sql(format('UPDATE public.route_stops SET route_id = %L WHERE id = %L', 'RU' || tag, 'ST' || tag));
  PERFORM pg_temp.refused('s1 moving a stop to another route', r);
  r := pg_temp.try_sql(format('UPDATE public.route_stops SET deleted_at = now() WHERE id = %L', 'ST' || tag));
  PERFORM pg_temp.refused('s1 deleting a stop', r);
  ok := ok || 's1: stop outcome open; moving or deleting a stop locked'::text;

  -- r1
  PERFORM pg_temp.eqt('r1 open rpc', public.plan_lock_open_rpc('reconcile_vehicle_route')::text, 'true');
  PERFORM pg_temp.eqt('r1 marker', (SELECT (position('app.plan_lock_open' in prosrc) > 0)::text FROM pg_proc
     WHERE proname = 'reconcile_vehicle_route' AND pronamespace = 'public'::regnamespace), 'true');
  PERFORM pg_temp.req('rpc/reconcile_vehicle_route', '{"x-live-write":"1"}');
  r := pg_temp.try_sql(format('UPDATE public.routes SET status = %L WHERE id = %L', 'COMPLETED', 'RT' || tag));
  PERFORM pg_temp.refused('r1 without the marker', r);
  PERFORM set_config('app.plan_lock_open', 'reconcile_vehicle_route', true);
  r := pg_temp.try_sql(format('UPDATE public.routes SET status = %L WHERE id = %L', 'COMPLETED', 'RT' || tag));
  PERFORM pg_temp.eqt('r1 under the open RPC', r, NULL);
  PERFORM pg_temp.req('rpc/dispatch_vehicle_route', '{"x-live-write":"1"}');
  PERFORM set_config('app.plan_lock_open', 'reconcile_vehicle_route', true);
  r := pg_temp.try_sql(format('UPDATE public.routes SET status = %L WHERE id = %L', 'DISPATCHED', 'RU' || tag));
  PERFORM pg_temp.refused('r1 marker under another RPC opens nothing', r);
  ok := ok || 'r1: reconcile_vehicle_route is an open RPC with its marker; the marker opens nothing elsewhere'::text;

  -- e1, e2: the 20270217 row-content EMI door. 20270222 replaced it with the
  -- pay_loan_emi / reverse_loan_emi marker (plan_lock_emi_marker_door_test.sql),
  -- so these run only while the old door is in place.
  IF to_regprocedure('public._plan_lock_open_insert(text,jsonb)') IS NULL THEN
    ok := ok || 'e1/e2: skipped, replaced by 20270222 (see plan_lock_emi_marker_door_test.sql)'::text;
  ELSE
    -- e1
    PERFORM pg_temp.req('account_transactions', '{"x-live-write":"1"}');
    r := pg_temp.try_sql(format('INSERT INTO public.account_transactions (id, tenant_id, account_id, date, direction, amount, ref_type, ref_id, note) VALUES (%L, %L, %L, current_date, %L, 1000, %L, %L, %L)',
                                'AE' || tag, tP, 'BK' || tag, 'OUT', 'LOAN_EMI', 'LN' || tag, 'Loan payment · Van loan (int ₹20 + prin ₹980)'));
    PERFORM pg_temp.eqt('e1 EMI row', r, NULL);
    PERFORM pg_temp.req('expenses', '{"x-live-write":"1"}');
    r := pg_temp.try_sql(format('INSERT INTO public.expenses (id, tenant_id, note, amount, category, date) VALUES (%L, %L, %L, 20, %L, current_date)',
                                'EX' || tag, tP, 'Loan interest · Van loan', 'Interest'));
    PERFORM pg_temp.eqt('e1 its interest line', r, NULL);
    r := pg_temp.try_sql(format('INSERT INTO public.expenses (id, tenant_id, note, amount, category, date) VALUES (%L, %L, %L, 20, %L, current_date)',
                                'EY' || tag, tP, 'Loan interest · Other loan', 'Interest'));
    PERFORM pg_temp.refused('e1 interest with no EMI behind it', r);
    PERFORM pg_temp.req('account_transactions', '{"x-live-write":"1"}');
    r := pg_temp.try_sql(format('INSERT INTO public.account_transactions (id, tenant_id, account_id, date, direction, amount, ref_type, ref_id) VALUES (%L, %L, %L, current_date, %L, 10, %L, %L)',
                                'AF' || tag, tP, 'BK' || tag, 'OUT', 'LOAN_EMI', 'BK' || tag));
    PERFORM pg_temp.refused('e1 EMI to a bank account', r);
    r := pg_temp.try_sql(format('INSERT INTO public.account_transactions (id, tenant_id, account_id, date, direction, amount, ref_type) VALUES (%L, %L, %L, current_date, %L, 10, %L)',
                                'AG' || tag, tP, 'BK' || tag, 'OUT', 'TRANSFER'));
    PERFORM pg_temp.refused('e1 a transfer', r);
    ok := ok || 'e1: loan EMI and its interest open; look-alikes and a transfer locked'::text;

    -- e2
    PERFORM pg_temp.req('account_transactions', '{"x-live-write":"1"}');
    r := pg_temp.try_sql(format('INSERT INTO public.account_transactions (id, tenant_id, account_id, date, direction, amount, ref_type, ref_id, note) VALUES (%L, %L, %L, current_date, %L, 0, %L, %L, %L)',
                                'B0' || tag, tP, 'BK' || tag, 'OUT', 'LOAN_EMI', 'LN' || tag, 'Loan payment · Van loan (int ₹0 + prin ₹0)'));
    PERFORM pg_temp.refused('e2 amount 0', r);
    r := pg_temp.try_sql(format('INSERT INTO public.account_transactions (id, tenant_id, account_id, date, direction, amount, ref_type, ref_id, note) VALUES (%L, %L, %L, current_date, %L, 100, %L, %L, %L)',
                                'B1' || tag, tP, 'LN' || tag, 'OUT', 'LOAN_EMI', 'LN' || tag, 'Loan payment · Van loan (int ₹5 + prin ₹95)'));
    PERFORM pg_temp.refused('e2 paid from the loan itself', r);
    r := pg_temp.try_sql(format('INSERT INTO public.account_transactions (id, tenant_id, account_id, date, direction, amount, ref_type, ref_id, note) VALUES (%L, %L, %L, current_date, %L, 100, %L, %L, %L)',
                                'B2' || tag, tP, 'BQ' || tag, 'OUT', 'LOAN_EMI', 'LN' || tag, 'Loan payment · Van loan (int ₹5 + prin ₹95)'));
    PERFORM pg_temp.refused('e2 paid from another shop''s account', r);
    PERFORM pg_temp.req('expenses', '{"x-live-write":"1"}');
    r := pg_temp.try_sql(format('INSERT INTO public.expenses (id, tenant_id, note, amount, category, date) VALUES (%L, %L, %L, 20, %L, current_date)',
                                'EZ' || tag, tP, 'Loan interest · Van loan', 'Interest'));
    PERFORM pg_temp.refused('e2 a second interest line for one EMI', r);
    r := pg_temp.try_sql(format('INSERT INTO public.expenses (id, tenant_id, note, amount, category, date) VALUES (%L, %L, %L, 20, %L, current_date)',
                                'EW' || tag, tP, 'Loan interest · %', 'Interest'));
    PERFORM pg_temp.refused('e2 a wildcard name', r);
    -- a loan whose name has _ in it: its own interest is open, a look-alike name is not
    PERFORM pg_temp.req('account_transactions', '{"x-live-write":"1"}');
    r := pg_temp.try_sql(format('INSERT INTO public.account_transactions (id, tenant_id, account_id, date, direction, amount, ref_type, ref_id, note) VALUES (%L, %L, %L, current_date, %L, 500, %L, %L, %L)',
                                'B3' || tag, tP, 'BK' || tag, 'OUT', 'LOAN_EMI', 'LP' || tag, 'Loan payment · Shop_loan (int ₹40 + prin ₹460)'));
    PERFORM pg_temp.eqt('e2 EMI on Shop_loan', r, NULL);
    PERFORM pg_temp.req('expenses', '{"x-live-write":"1"}');
    r := pg_temp.try_sql(format('INSERT INTO public.expenses (id, tenant_id, note, amount, category, date) VALUES (%L, %L, %L, 40, %L, current_date)',
                                'EV' || tag, tP, 'Loan interest · ShopXloan', 'Interest'));
    PERFORM pg_temp.refused('e2 _ does not match any letter', r);
    r := pg_temp.try_sql(format('INSERT INTO public.expenses (id, tenant_id, note, amount, category, date) VALUES (%L, %L, %L, 600, %L, current_date)',
                                'EU' || tag, tP, 'Loan interest · Shop_loan', 'Interest'));
    PERFORM pg_temp.refused('e2 interest above the EMI', r);
    r := pg_temp.try_sql(format('INSERT INTO public.expenses (id, tenant_id, note, amount, category, date) VALUES (%L, %L, %L, 41, %L, current_date)',
                                'ET' || tag, tP, 'Loan interest · Shop_loan', 'Interest'));
    PERFORM pg_temp.refused('e2 interest not the EMI''s figure', r);
    r := pg_temp.try_sql(format('INSERT INTO public.expenses (id, tenant_id, note, amount, category, date) VALUES (%L, %L, %L, 40, %L, current_date)',
                                'ES' || tag, tP, 'Loan interest · Shop_loan', 'Interest'));
    PERFORM pg_temp.eqt('e2 the right interest line', r, NULL);
    ok := ok || 'e2: amount 0, paying from the loan or another shop, wildcards, a 2nd interest line, wrong or too-big interest all locked'::text;
  END IF;

  -- t1
  PERFORM pg_temp.eqt('t1 nothing flagged', (SELECT count(*)::text FROM public.plan_limit_overages WHERE tenant_id = tP), '0');
  ok := ok || 't1: nothing open was flagged'::text;

  RAISE EXCEPTION 'ALL OK (rolled back): %', array_to_string(ok, ' | ');
END $t$;
