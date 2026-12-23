-- ==============================================================
-- Plan limits on the server (20270207)
-- ==============================================================
-- Exercises 20270207_plan_limits_server.sql through the real functions and
-- triggers. Side-effect-free: one DO block that ends in RAISE EXCEPTION, so it
-- always rolls back. A pass ends with 'ALL OK' and the list of checks; a
-- failed check raises 'FAIL ...' instead.
--
-- Builds its own throwaway shop with FRESH ids each run (DEV soft-deletes, so
-- a reused id would silently no-op). Run on DEV only.
--
-- Filler bills are written with app.restoring = on, which makes every guarded
-- trigger (this one included) stand aside: they only fill the month.
--
--   a  Growth, under the limit: an online bill is taken
--   b  exactly at the limit: the 300th bill is taken, the 301st online is refused
--   c  over the limit, offline: web/phone call (no online proof), till offline,
--      till batch: all accepted and written to plan_limit_overages
--   d  documents without a sale: Invoice only refused online; the invoice of a
--      sale is not a second bill; a nightly (no sign-in) invoice is accepted
--   e  month rollover: next month starts at 0
--   f  get_plan_usage: used / limit / warning
--   g  Pro: no bill limit;  h  trial on Growth resolves to Pro: no bill limit
--   i  user cap on Growth (1): a second login refused, inactive allowed,
--      re-activation refused
--   j  shop already above the cap keeps its users and can edit them
--   k  Pro user cap (3)
--   l  restore stands aside
--   m  legacy STARTER (any case): Growth for limits; get_my_effective_plan unchanged
--   n  Free is not enforced: a lapsed trial and a lapsed paid shop are neither
--      refused nor flagged, and may add logins
--   o  login cap cannot be bypassed: GLOBAL_ADMIN -> STAFF, lowercase/spaced
--      'active', un-delete, move from another shop, upsert that activates
--   p  an upsert that activates nobody (inactive / deleted login, no status
--      field) is never refused
--   q  month bucketing: a zoned time is read in India; NULL / unreadable
--      dates fall to created_at (counted, and refused at the limit)
--   r  internal helpers are not executable by anon / authenticated

CREATE OR REPLACE FUNCTION pg_temp.eq(p_label text, p_got numeric, p_want numeric) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  IF p_got IS DISTINCT FROM p_want THEN
    RAISE EXCEPTION 'FAIL %: got % want %', p_label, p_got, p_want;
  END IF;
END $$;

CREATE OR REPLACE FUNCTION pg_temp.eqt(p_label text, p_got text, p_want text) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  IF p_got IS DISTINCT FROM p_want THEN
    RAISE EXCEPTION 'FAIL %: got % want %', p_label, p_got, p_want;
  END IF;
END $$;

CREATE OR REPLACE FUNCTION pg_temp.sell(p_id text, p_source text, p_date text) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  PERFORM public.process_sale(
    p_id             => p_id,
    p_shop_id        => NULL,
    p_items          => '[]'::jsonb,
    p_total_amount   => 10,
    p_payment_method => 'CASH',
    p_payment_status => 'PAID',
    p_date           => p_date,
    p_user_id        => current_setting('pl_test.user')::uuid,
    p_tenant_id      => current_setting('pl_test.tenant')::uuid,
    p_source_app     => p_source,
    p_paid_amount    => 10);
END $$;

-- The refusal's message, or NULL when the sale was taken.
CREATE OR REPLACE FUNCTION pg_temp.try_sell(p_id text, p_source text, p_date text) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE v_msg text; v_state text;
BEGIN
  PERFORM pg_temp.sell(p_id, p_source, p_date);
  RETURN NULL;
EXCEPTION WHEN others THEN
  GET STACKED DIAGNOSTICS v_msg = MESSAGE_TEXT, v_state = RETURNED_SQLSTATE;
  RETURN v_state || ' ' || v_msg;
END $$;

CREATE OR REPLACE FUNCTION pg_temp.fill(p_prefix text, p_n int, p_date text) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('app.restoring', 'on', true);
  INSERT INTO public.sales (id, tenant_id, date, "totalAmount", "paidAmount", "paymentMethod", "paymentStatus", items)
  SELECT p_prefix || g, current_setting('pl_test.tenant')::uuid, p_date, 10, 10, 'CASH', 'PAID', '[]'::jsonb
    FROM generate_series(1, p_n) g;
  PERFORM set_config('app.restoring', '', true);
END $$;

CREATE OR REPLACE FUNCTION pg_temp.add_user(p_id text, p_tenant uuid, p_status text) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE v_msg text; v_state text;
BEGIN
  INSERT INTO public.users (id, name, tenant_id, roles, status)
  VALUES (p_id, 'pl test staff', p_tenant, ARRAY['STAFF'], p_status);
  RETURN NULL;
EXCEPTION WHEN others THEN
  GET STACKED DIAGNOSTICS v_msg = MESSAGE_TEXT, v_state = RETURNED_SQLSTATE;
  RETURN v_state || ' ' || v_msg;
END $$;

CREATE OR REPLACE FUNCTION pg_temp.set_status(p_id text, p_status text) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE v_msg text; v_state text;
BEGIN
  UPDATE public.users SET status = p_status WHERE id = p_id;
  RETURN NULL;
EXCEPTION WHEN others THEN
  GET STACKED DIAGNOSTICS v_msg = MESSAGE_TEXT, v_state = RETURNED_SQLSTATE;
  RETURN v_state || ' ' || v_msg;
END $$;

DO $t$
DECLARE
  tag  text := substr(md5(gen_random_uuid()::text), 1, 8);
  t    uuid := gen_random_uuid();
  u    uuid := gen_random_uuid();
  t2   uuid := gen_random_uuid();  u2 uuid := gen_random_uuid();
  t3   uuid := gen_random_uuid();  u3 uuid := gen_random_uuid();
  t4   uuid := gen_random_uuid();  u4 uuid := gen_random_uuid();
  t5   uuid := gen_random_uuid();  u5 uuid := gen_random_uuid();
  t6   uuid := gen_random_uuid();  u6 uuid := gen_random_uuid();
  t7   uuid := gen_random_uuid();
  t8   uuid := gen_random_uuid();  u8 uuid := gen_random_uuid();
  t9   uuid := gen_random_uuid();  u9 uuid := gen_random_uuid();
  a1   uuid := gen_random_uuid();  a2 uuid := gen_random_uuid();  a3 uuid := gen_random_uuid();
  dates text[];
  ca    timestamptz;
  i     int;
  mm    text;
  want  int;
  mp   text;
  pd   text;
  f    text;
  k    text;
  m    text := to_char(now() AT TIME ZONE 'Asia/Kolkata', 'YYYY-MM');
  d    text;
  dn   text;
  mn   text;
  r    text;
  j    jsonb;
  ok   text[] := ARRAY[]::text[];
BEGIN
  k  := 'PLT' || tag || '-';
  d  := m || '-01';
  mn := to_char((d::date + interval '1 month'), 'YYYY-MM');
  dn := mn || '-01';
  PERFORM set_config('pl_test.tenant', t::text, true);
  PERFORM set_config('pl_test.user', u::text, true);
  INSERT INTO public.tenants (id, name, slug, plan, status)
  VALUES (t, 'Plan limit test ' || tag, 'pl-test-' || tag, 'GROWTH', 'ACTIVE');
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (u::text, 'pl test owner', t, ARRAY['OWNER']);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', u, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', u::text, true);
  PERFORM set_config('request.headers', '{}', true);
  INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance, is_default)
  VALUES (k || 'CASH', t, 'Cash', 'CASH', 0, true);

  PERFORM pg_temp.eqt('plan in effect', public.effective_plan_of(t), 'GROWTH');

  -- a. under the limit: 298 filled, an online bill (x-bill-online) is taken
  PERFORM pg_temp.fill(k || 'F', 298, d);
  PERFORM pg_temp.eq('a filled', public.shop_bill_usage(t, m), 298);
  PERFORM set_config('request.headers', '{"x-bill-online":"1"}', true);
  r := pg_temp.try_sell(k || 'A1', 'WEB', d);
  PERFORM pg_temp.eqt('a online 299th taken', r, NULL);
  ok := ok || 'a: 299th bill online taken'::text;

  -- b. exactly at the limit: the 300th is taken, the 301st online refused
  r := pg_temp.try_sell(k || 'B1', 'WEB', d);
  PERFORM pg_temp.eqt('b 300th taken', r, NULL);
  PERFORM pg_temp.eq('b used', public.shop_bill_usage(t, m), 300);
  r := pg_temp.try_sell(k || 'B2', 'WEB', d);
  IF r IS NULL OR r NOT LIKE '23514 PLAN_BILL_LIMIT:%' THEN
    RAISE EXCEPTION 'FAIL b 301st online should be refused, got %', r;
  END IF;
  PERFORM pg_temp.eq('b refused bill not saved', (SELECT count(*) FROM public.sales WHERE id = k || 'B2'), 0);
  -- a till bill sent online, and an appointment, are refused the same way
  PERFORM set_config('request.headers', '{}', true);
  r := pg_temp.try_sell(k || 'B3', 'TILL', d);
  IF r IS NULL OR r NOT LIKE '23514 PLAN_BILL_LIMIT:%' THEN RAISE EXCEPTION 'FAIL b till online should be refused, got %', r; END IF;
  r := pg_temp.try_sell(k || 'B4', 'APPOINTMENT', d);
  IF r IS NULL OR r NOT LIKE '23514 PLAN_BILL_LIMIT:%' THEN RAISE EXCEPTION 'FAIL b appointment should be refused, got %', r; END IF;
  ok := ok || ('b: 300th taken; 301st refused online (web header, till online, appointment): ' || left(r, 60))::text;

  -- c. over the limit, offline-capable channels: accepted + flagged
  r := pg_temp.try_sell(k || 'C1', 'WEB', d);       -- no header: queued or not, cannot tell
  PERFORM pg_temp.eqt('c web taken', r, NULL);
  r := pg_temp.try_sell(k || 'C2', 'MOBILE', d);
  PERFORM pg_temp.eqt('c phone taken', r, NULL);
  PERFORM set_config('app.till_offline_accept', k || 'C3', true);
  r := pg_temp.try_sell(k || 'C3', 'TILL', d);
  PERFORM set_config('app.till_offline_accept', '', true);
  PERFORM pg_temp.eqt('c till offline taken', r, NULL);
  PERFORM set_config('app.till_receive', 'on', true);
  r := pg_temp.try_sell(k || 'C4', 'DESKTOP', d);
  PERFORM set_config('app.till_receive', '', true);
  PERFORM pg_temp.eqt('c till batch taken', r, NULL);
  -- an offline marker wins over the online header
  PERFORM set_config('request.headers', '{"x-bill-online":"1"}', true);
  PERFORM set_config('app.till_offline_accept', k || 'C5', true);
  r := pg_temp.try_sell(k || 'C5', 'TILL', d);
  PERFORM set_config('app.till_offline_accept', '', true);
  PERFORM set_config('request.headers', '{}', true);
  PERFORM pg_temp.eqt('c offline marker beats header', r, NULL);
  PERFORM pg_temp.eqt('c flags',
    (SELECT string_agg(doc_id || ':' || reason || ':' || used_before || '/' || bill_limit, ',' ORDER BY doc_id)
       FROM public.plan_limit_overages WHERE tenant_id = t),
    k || 'C1:CHANNEL_NOT_TOLD_APART:300/300,' || k || 'C2:CHANNEL_NOT_TOLD_APART:301/300,'
      || k || 'C3:TILL_OFFLINE:302/300,' || k || 'C4:TILL_BATCH_OFFLINE:303/300,'
      || k || 'C5:TILL_OFFLINE:304/300');
  PERFORM pg_temp.eq('c used', public.shop_bill_usage(t, m), 305);
  ok := ok || 'c: 5 bills over the limit accepted and flagged (web, phone, till offline, till batch, marker beats header)'::text;

  -- d. documents without a sale
  BEGIN
    PERFORM public.create_invoice_only(k || 'D1', jsonb_build_object('client_name', 'pl test customer', 'estimate_date', d));
    RAISE EXCEPTION 'FAIL d invoice only should be refused';
  EXCEPTION WHEN check_violation THEN
    GET STACKED DIAGNOSTICS r = MESSAGE_TEXT;
    IF r NOT LIKE 'PLAN_BILL_LIMIT:%' THEN RAISE EXCEPTION 'FAIL d invoice only: %', r; END IF;
  END;
  PERFORM pg_temp.eq('d invoice only not saved', (SELECT count(*) FROM public.estimates WHERE id = k || 'D1'), 0);
  -- a quotation is not a bill
  INSERT INTO public.estimates (id, tenant_id, estimate_number, doc_type, status, estimate_date)
  VALUES (k || 'D2', t, 'Q-' || tag, 'QUOTATION', 'DRAFT', d);
  -- the invoice of a sale is the same bill: taken, not counted
  INSERT INTO public.invoices (id, tenant_id, invoice_number, sale_id, invoice_date)
  VALUES (k || 'D3', t, 'PLT-' || tag || '-1', k || 'A1', d);
  -- a signed-in invoice with no sale is a new bill: refused
  BEGIN
    INSERT INTO public.invoices (id, tenant_id, invoice_number, invoice_date)
    VALUES (k || 'D4', t, 'PLT-' || tag || '-2', d);
    RAISE EXCEPTION 'FAIL d signed-in invoice without a sale should be refused';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  -- the nightly job (no sign-in): accepted, flagged AUTOMATIC
  PERFORM set_config('request.jwt.claims', '', true);
  PERFORM set_config('request.jwt.claim.sub', '', true);
  INSERT INTO public.invoices (id, tenant_id, invoice_number, invoice_date)
  VALUES (k || 'D5', t, 'PLT-' || tag || '-3', d);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', u, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', u::text, true);
  PERFORM pg_temp.eqt('d nightly flag', (SELECT reason FROM public.plan_limit_overages WHERE doc_id = k || 'D5'), 'AUTOMATIC');
  PERFORM pg_temp.eq('d used (sale invoice + quotation not counted, nightly counted)', public.shop_bill_usage(t, m), 306);
  ok := ok || 'd: invoice-only refused, quotation and sale invoice not counted, nightly invoice accepted + flagged'::text;

  -- e. month rollover: next month starts again
  PERFORM pg_temp.eq('e next month empty', public.shop_bill_usage(t, mn), 0);
  PERFORM set_config('request.headers', '{"x-bill-online":"1"}', true);
  r := pg_temp.try_sell(k || 'E1', 'WEB', dn);
  PERFORM set_config('request.headers', '{}', true);
  PERFORM pg_temp.eqt('e next month online taken', r, NULL);
  PERFORM pg_temp.eq('e next month used', public.shop_bill_usage(t, mn), 1);
  PERFORM pg_temp.eq('e this month unchanged', public.shop_bill_usage(t, m), 306);
  ok := ok || 'e: a bill dated next month counts in next month (1), this month stays 306'::text;

  -- f. what the apps read
  j := public.get_plan_usage();
  PERFORM pg_temp.eqt('f plan', j->>'plan', 'GROWTH');
  PERFORM pg_temp.eq('f used', (j->>'bills_used')::int, 306);
  PERFORM pg_temp.eq('f limit', (j->>'bills_limit')::int, 300);
  PERFORM pg_temp.eq('f left', (j->>'bills_left')::int, 0);
  PERFORM pg_temp.eq('f pct', (j->>'bills_pct')::int, 100);
  PERFORM pg_temp.eqt('f warning', j->>'bills_warning', 'true');
  PERFORM pg_temp.eqt('f reached', j->>'bills_reached', 'true');
  PERFORM pg_temp.eq('f over accepted', (j->>'bills_over_limit_accepted')::int, 6);
  PERFORM pg_temp.eq('f users', (j->>'users_active')::int, 1);
  PERFORM pg_temp.eq('f users limit', (j->>'users_limit')::int, 1);
  ok := ok || ('f: get_plan_usage ' || j::text)::text;

  -- g. Pro: no bill limit
  UPDATE public.tenants SET plan = 'PRO' WHERE id = t;
  PERFORM set_config('request.headers', '{"x-bill-online":"1"}', true);
  r := pg_temp.try_sell(k || 'G1', 'WEB', d);
  PERFORM pg_temp.eqt('g pro online taken', r, NULL);
  PERFORM pg_temp.eq('g not flagged', (SELECT count(*) FROM public.plan_limit_overages WHERE doc_id = k || 'G1'), 0);
  j := public.get_plan_usage();
  PERFORM pg_temp.eqt('g limit null', j->>'bills_limit', NULL);
  PERFORM pg_temp.eqt('g warning false', j->>'bills_warning', 'false');
  ok := ok || 'g: Pro at 307 bills, online bill taken, no flag, limit null'::text;

  -- h. a trial on Growth resolves to Pro: no bill limit
  UPDATE public.tenants SET plan = 'GROWTH', status = 'TRIAL', trial_end_date = now() + interval '30 days' WHERE id = t;
  PERFORM pg_temp.eqt('h trial resolves to pro', public.effective_plan_of(t), 'PRO');
  r := pg_temp.try_sell(k || 'H1', 'WEB', d);
  PERFORM pg_temp.eqt('h trial online taken', r, NULL);
  PERFORM set_config('request.headers', '{}', true);
  ok := ok || 'h: trial shop (Growth -> Pro) takes an online bill at 308'::text;

  -- i. user cap on Growth: 1 login
  UPDATE public.tenants SET plan = 'GROWTH', status = 'ACTIVE', trial_end_date = NULL WHERE id = t;
  r := pg_temp.add_user(k || 'U2', t, 'ACTIVE');
  IF r IS NULL OR r NOT LIKE '23514 PLAN_USER_LIMIT:%' THEN RAISE EXCEPTION 'FAIL i second login should be refused, got %', r; END IF;
  r := pg_temp.add_user(k || 'U3', t, 'INACTIVE');
  PERFORM pg_temp.eqt('i inactive login allowed', r, NULL);
  r := pg_temp.set_status(k || 'U3', 'ACTIVE');
  IF r IS NULL OR r NOT LIKE '23514 PLAN_USER_LIMIT:%' THEN RAISE EXCEPTION 'FAIL i re-activation should be refused, got %', r; END IF;
  PERFORM pg_temp.eqt('i still inactive', (SELECT status FROM public.users WHERE id = k || 'U3'), 'INACTIVE');
  ok := ok || ('i: Growth 2nd login refused, inactive kept, re-activation refused: ' || left(r, 70))::text;

  -- j. a shop already above the cap (3 active on Growth) keeps them
  PERFORM set_config('app.restoring', 'on', true);
  INSERT INTO public.users (id, name, tenant_id, roles, status)
  VALUES (k || 'U4', 'pl old staff', t, ARRAY['STAFF'], 'ACTIVE'), (k || 'U5', 'pl old staff', t, ARRAY['STAFF'], 'ACTIVE');
  PERFORM set_config('app.restoring', '', true);
  PERFORM pg_temp.eq('j three active', public.shop_active_users(t), 3);
  UPDATE public.users SET roles = ARRAY['SALES'] WHERE id = k || 'U4';                 -- edit: allowed
  INSERT INTO public.users (id, name, tenant_id, roles, status)                          -- upsert of an existing user
  VALUES (k || 'U5', 'pl renamed', t, ARRAY['STAFF'], 'ACTIVE')
  ON CONFLICT (id) DO UPDATE SET name = EXCLUDED.name, status = EXCLUDED.status;
  PERFORM pg_temp.eqt('j upsert kept', (SELECT name FROM public.users WHERE id = k || 'U5'), 'pl renamed');
  r := pg_temp.set_status(k || 'U5', 'INACTIVE');
  PERFORM pg_temp.eqt('j switch off allowed', r, NULL);
  r := pg_temp.set_status(k || 'U5', 'ACTIVE');
  IF r IS NULL OR r NOT LIKE '23514 PLAN_USER_LIMIT:%' THEN RAISE EXCEPTION 'FAIL j switching back on above the cap should be refused, got %', r; END IF;
  ok := ok || 'j: shop above cap keeps 3 logins, edits + upsert work, switch-off works, switch-back-on refused'::text;

  -- k. Pro: 3 logins
  UPDATE public.tenants SET plan = 'PRO' WHERE id = t;
  UPDATE public.users SET status = 'INACTIVE' WHERE id IN (k || 'U4');
  PERFORM pg_temp.eq('k one active... owner + U4 off + U5 off', public.shop_active_users(t), 1);
  r := pg_temp.set_status(k || 'U4', 'ACTIVE');  PERFORM pg_temp.eqt('k 2nd', r, NULL);
  r := pg_temp.set_status(k || 'U5', 'ACTIVE');  PERFORM pg_temp.eqt('k 3rd', r, NULL);
  r := pg_temp.set_status(k || 'U3', 'ACTIVE');
  IF r IS NULL OR r NOT LIKE '23514 PLAN_USER_LIMIT:%' THEN RAISE EXCEPTION 'FAIL k 4th on Pro should be refused, got %', r; END IF;
  ok := ok || 'k: Pro takes 3 logins, refuses the 4th'::text;

  -- l. restore stands aside (Growth, far over the limit, online header)
  UPDATE public.tenants SET plan = 'GROWTH' WHERE id = t;
  PERFORM set_config('request.headers', '{"x-bill-online":"1"}', true);
  PERFORM set_config('app.restoring', 'on', true);
  INSERT INTO public.sales (id, tenant_id, date, "totalAmount", items) VALUES (k || 'L1', t, d, 1, '[]'::jsonb);
  INSERT INTO public.users (id, name, tenant_id, roles, status) VALUES (k || 'U6', 'pl restored', t, ARRAY['STAFF'], 'ACTIVE');
  PERFORM set_config('app.restoring', '', true);
  PERFORM set_config('request.headers', '{}', true);
  PERFORM pg_temp.eq('l not flagged', (SELECT count(*) FROM public.plan_limit_overages WHERE doc_id = k || 'L1'), 0);
  ok := ok || 'l: with app.restoring on, bill + login over the caps are written, nothing flagged'::text;

  -- m. legacy STARTER, lowercase: Growth for LIMITS. get_my_effective_plan
  --    (feature gates) answered FREE for STARTER before this migration and
  --    still does.
  INSERT INTO public.tenants (id, name, slug, plan, status) VALUES (t2, 'pl starter ' || tag, 'pl-st-' || tag, 'starter', 'ACTIVE');
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (u2::text, 'pl st owner', t2, ARRAY['OWNER']);
  PERFORM pg_temp.eqt('m feature plan unchanged', public.effective_plan_of(t2), 'FREE');
  PERFORM pg_temp.eqt('m limits plan', public.limits_plan_of(t2), 'GROWTH');
  PERFORM set_config('request.jwt.claims', json_build_object('sub', u2, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', u2::text, true);
  PERFORM pg_temp.eqt('m get_my_effective_plan unchanged', public.get_my_effective_plan(), 'FREE');
  PERFORM pg_temp.eqt('m get_plan_usage plan', public.get_plan_usage()->>'plan', 'GROWTH');
  PERFORM set_config('pl_test.tenant', t2::text, true);
  PERFORM set_config('pl_test.user', u2::text, true);
  PERFORM pg_temp.fill(k || 'SF', 300, d);
  PERFORM set_config('request.headers', '{"x-bill-online":"1"}', true);
  r := pg_temp.try_sell(k || 'S1', 'WEB', d);
  PERFORM set_config('request.headers', '{}', true);
  IF r IS NULL OR r NOT LIKE '23514 PLAN_BILL_LIMIT:%' THEN RAISE EXCEPTION 'FAIL m starter 301st should be refused, got %', r; END IF;
  r := pg_temp.add_user(k || 'SU2', t2, 'ACTIVE');
  IF r IS NULL OR r NOT LIKE '23514 PLAN_USER_LIMIT:%' THEN RAISE EXCEPTION 'FAIL m starter 2nd login should be refused, got %', r; END IF;
  ok := ok || 'm: starter shop limited as Growth (301st refused, 2nd login refused); get_my_effective_plan still FREE'::text;

  -- n. Free is not enforced: lapsed trial, lapsed paid
  INSERT INTO public.tenants (id, name, slug, plan, status, trial_end_date)
  VALUES (t3, 'pl lapsed trial ' || tag, 'pl-lt-' || tag, 'GROWTH', 'TRIAL', now() - interval '60 days');
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (u3::text, 'pl lt owner', t3, ARRAY['OWNER']);
  INSERT INTO public.tenants (id, name, slug, plan, status, plan_paid_until)
  VALUES (t4, 'pl lapsed paid ' || tag, 'pl-lp-' || tag, 'GROWTH', 'ACTIVE', now() - interval '60 days');
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (u4::text, 'pl lp owner', t4, ARRAY['OWNER']);
  PERFORM pg_temp.eqt('n lapsed trial is free', public.limits_plan_of(t3), 'FREE');
  PERFORM pg_temp.eqt('n lapsed paid is free', public.limits_plan_of(t4), 'FREE');
  PERFORM set_config('request.headers', '{"x-bill-online":"1"}', true);
  INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance, is_default)
  VALUES (k || 'CASH3', t3, 'Cash', 'CASH', 0, true), (k || 'CASH4', t4, 'Cash', 'CASH', 0, true);
  PERFORM set_config('pl_test.tenant', t3::text, true);
  PERFORM set_config('pl_test.user', u3::text, true);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', u3, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', u3::text, true);
  PERFORM pg_temp.fill(k || 'NF', 150, d);
  r := pg_temp.try_sell(k || 'N1', 'WEB', d);
  PERFORM pg_temp.eqt('n lapsed trial online bill taken', r, NULL);
  PERFORM set_config('pl_test.tenant', t4::text, true);
  PERFORM set_config('pl_test.user', u4::text, true);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', u4, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', u4::text, true);
  PERFORM pg_temp.fill(k || 'NG', 150, d);
  r := pg_temp.try_sell(k || 'N2', 'MOBILE', d);
  PERFORM pg_temp.eqt('n lapsed paid online bill taken', r, NULL);
  PERFORM set_config('request.headers', '{}', true);
  PERFORM pg_temp.eq('n nothing flagged', (SELECT count(*) FROM public.plan_limit_overages WHERE tenant_id IN (t3, t4)), 0);
  r := pg_temp.add_user(k || 'NU2', t3, 'ACTIVE');
  PERFORM pg_temp.eqt('n lapsed trial 2nd login allowed', r, NULL);
  r := pg_temp.add_user(k || 'NU3', t4, 'ACTIVE');
  PERFORM pg_temp.eqt('n lapsed paid 2nd login allowed', r, NULL);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', u3, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', u3::text, true);
  j := public.get_plan_usage();
  PERFORM pg_temp.eqt('n enforced false', j->>'enforced', 'false');
  PERFORM pg_temp.eqt('n no warning', j->>'bills_warning', 'false');
  PERFORM pg_temp.eqt('n not reached', j->>'bills_reached', 'false');
  PERFORM pg_temp.eq('n shown limit', (j->>'bills_limit')::int, 100);
  -- D: not enforced -> nothing is "left" and there is no percentage
  PERFORM pg_temp.eqt('n bills_left null', j->>'bills_left', NULL);
  PERFORM pg_temp.eqt('n bills_pct null', j->>'bills_pct', NULL);
  PERFORM pg_temp.eqt('n users_left null', j->>'users_left', NULL);
  PERFORM pg_temp.eq('n bills_used still shown', (j->>'bills_used')::int, 151);
  ok := ok || ('n: lapsed trial + lapsed paid (Free) at 151 bills: online bills taken, nothing flagged, 2nd login allowed; ' || j::text)::text;

  -- o. login cap bypasses closed (Growth shop t5, owner only = full)
  INSERT INTO public.tenants (id, name, slug, plan, status) VALUES (t5, 'pl seats ' || tag, 'pl-se-' || tag, 'GROWTH', 'ACTIVE');
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (u5::text, 'pl se owner', t5, ARRAY['OWNER']);
  -- Run as an operator session (no JWT) so the separate platform-admin guard
  -- (fix/sale-caller-check, 20270208-09) stands aside: this case proves the
  -- SEAT guard alone refuses the GLOBAL_ADMIN -> STAFF switch.
  PERFORM set_config('request.jwt.claims', '', true);
  PERFORM set_config('request.jwt.claim.sub', '', true);
  INSERT INTO public.users (id, name, tenant_id, roles, status) VALUES (k || 'OGA', 'pl ga', t5, ARRAY['GLOBAL_ADMIN'], 'ACTIVE');
  BEGIN
    UPDATE public.users SET roles = ARRAY['STAFF'] WHERE id = k || 'OGA';
    RAISE EXCEPTION 'FAIL o GLOBAL_ADMIN -> STAFF should be refused';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  r := pg_temp.add_user(k || 'OLC', t5, 'active ');
  IF r IS NULL OR r NOT LIKE '23514 PLAN_USER_LIMIT:%' THEN RAISE EXCEPTION 'FAIL o lowercase active should be refused, got %', r; END IF;
  r := pg_temp.set_status(k || 'OGA', 'INACTIVE');
  PERFORM pg_temp.eqt('o ga switched off', r, NULL);
  -- moved in from another shop
  BEGIN
    UPDATE public.users SET tenant_id = t5 WHERE id = k || 'NU2';
    RAISE EXCEPTION 'FAIL o move into a full shop should be refused';
  EXCEPTION WHEN check_violation THEN NULL;
  END;

  PERFORM set_config('request.jwt.claims', json_build_object('sub', u5, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', u5::text, true);

  -- p. upserts that activate nobody are never refused; one that does is
  PERFORM set_config('app.restoring', 'on', true);
  INSERT INTO public.users (id, name, tenant_id, roles, status, deleted_at)
  VALUES (k || 'P1', 'pl p1', t5, ARRAY['STAFF'], 'INACTIVE', NULL),
         (k || 'P2', 'pl p2', t5, ARRAY['STAFF'], 'ACTIVE', now());
  PERFORM set_config('app.restoring', '', true);
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (k || 'P1', 'pl p1 renamed', t5, ARRAY['STAFF'])
    ON CONFLICT (id) DO UPDATE SET name = EXCLUDED.name, roles = EXCLUDED.roles;
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (k || 'P2', 'pl p2 renamed', t5, ARRAY['STAFF'])
    ON CONFLICT (id) DO UPDATE SET name = EXCLUDED.name, roles = EXCLUDED.roles;
  PERFORM pg_temp.eqt('p p1 kept inactive', (SELECT name || ':' || status FROM public.users WHERE id = k || 'P1'), 'pl p1 renamed:INACTIVE');
  PERFORM pg_temp.eqt('p p2 kept deleted', (SELECT name || ':' || (deleted_at IS NOT NULL)::text FROM public.users WHERE id = k || 'P2'), 'pl p2 renamed:true');
  BEGIN
    INSERT INTO public.users (id, name, tenant_id, roles, status) VALUES (k || 'P1', 'pl p1', t5, ARRAY['STAFF'], 'ACTIVE')
      ON CONFLICT (id) DO UPDATE SET status = EXCLUDED.status;
    RAISE EXCEPTION 'FAIL p upsert that activates should be refused';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  BEGIN
    UPDATE public.users SET deleted_at = NULL WHERE id = k || 'P2';
    RAISE EXCEPTION 'FAIL o un-delete into a full shop should be refused';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  -- a lowercase 'active' row already there takes a seat in the count
  PERFORM set_config('app.restoring', 'on', true);
  INSERT INTO public.users (id, name, tenant_id, roles, status) VALUES (k || 'P3', 'pl p3', t5, ARRAY['STAFF'], ' active');
  PERFORM set_config('app.restoring', '', true);
  PERFORM pg_temp.eq('o lowercase active counted', public.shop_active_users(t5), 2);
  ok := ok || 'o: GLOBAL_ADMIN->STAFF, lowercase active, move-in, un-delete, activating upsert all refused | p: non-activating upserts of inactive and deleted logins pass'::text;

  -- q. month bucketing (shop t5: nothing billed yet)
  mp := to_char(d::date - 1, 'YYYY-MM');
  pd := to_char(d::date - 1, 'YYYY-MM-DD') || 'T20:00:00.000Z';   -- 01:30 on the 1st, India
  PERFORM pg_temp.eqt('q zoned -> India', public.bill_month(pd, NULL), m);
  PERFORM pg_temp.eqt('q no zone as written', public.bill_month(to_char(d::date - 1, 'YYYY-MM-DD') || 'T20:00:00', NULL), mp);
  PERFORM pg_temp.eqt('q plain date', public.bill_month(to_char(d::date - 1, 'YYYY-MM-DD'), now()), mp);
  PERFORM pg_temp.eqt('q null -> created_at', public.bill_month(NULL, timestamptz '2026-03-31 20:00:00Z'), '2026-04');
  PERFORM pg_temp.eqt('q garbage -> created_at', public.bill_month('31/12/2026', timestamptz '2026-03-01 00:00:00Z'), '2026-03');
  PERFORM set_config('app.restoring', 'on', true);
  INSERT INTO public.sales (id, tenant_id, date, "totalAmount", "paidAmount", "paymentMethod", "paymentStatus", items) VALUES
    (k || 'Q1', t5, pd, 10, 10, 'CASH', 'PAID', '[]'::jsonb),
    (k || 'Q2', t5, NULL, 10, 10, 'CASH', 'PAID', '[]'::jsonb),
    (k || 'Q3', t5, 'yesterday', 10, 10, 'CASH', 'PAID', '[]'::jsonb);
  PERFORM set_config('app.restoring', '', true);
  PERFORM pg_temp.eq('q counted this month', public.shop_bill_usage(t5, m), 3);
  PERFORM pg_temp.eq('q not last month', public.shop_bill_usage(t5, mp), 0);
  -- at the limit, a signed-in invoice with NO date is checked in this month and refused
  PERFORM set_config('pl_test.tenant', t5::text, true);
  PERFORM set_config('pl_test.user', u5::text, true);
  PERFORM pg_temp.fill(k || 'QF', 297, d);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', u5, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', u5::text, true);
  BEGIN
    INSERT INTO public.invoices (id, tenant_id, invoice_number, invoice_date) VALUES (k || 'Q4', t5, 'PLQ-' || tag, NULL);
    RAISE EXCEPTION 'FAIL q undated invoice at the limit should be refused';
  EXCEPTION WHEN check_violation THEN
    GET STACKED DIAGNOSTICS f = MESSAGE_TEXT;
  END;
  ok := ok || ('q: zoned time read in India, NULL/unreadable by created_at and counted (3); undated bill at 300 refused: ' || left(f, 90))::text;

  -- r. grants
  IF has_function_privilege('anon', 'public.plan_limits(text)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.plan_limits(text)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.shop_bill_usage(uuid,text)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.limits_plan_of(uuid)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.bill_month(text,timestamptz)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.plan_seat_status(uuid)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.auth_login_by_email(text)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.auth_login_by_email(text)', 'EXECUTE')
     OR has_function_privilege('anon', 'public._bill_date_odd(text)', 'EXECUTE')
     OR NOT has_function_privilege('authenticated', 'public._bill_date_odd(text)', 'EXECUTE')   -- index predicate, see 20270207
     OR NOT has_function_privilege('service_role', 'public.auth_login_by_email(text)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.get_plan_usage()', 'EXECUTE')
     OR NOT has_function_privilege('authenticated', 'public.get_plan_usage()', 'EXECUTE') THEN
    RAISE EXCEPTION 'FAIL r grants';
  END IF;
  ok := ok || 'r: helpers closed to anon/authenticated; get_plan_usage signed-in only'::text;

  -- s. A + B: the seat rule cannot be dodged by spelling (Growth shop t6, full)
  INSERT INTO public.tenants (id, name, slug, plan, status) VALUES (t6, 'pl spell ' || tag, 'pl-sp-' || tag, 'GROWTH', 'ACTIVE');
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (u6::text, 'pl sp owner', t6, ARRAY['OWNER']);
  PERFORM set_config('request.jwt.claims', '', true);       -- operator session, as in o
  PERFORM set_config('request.jwt.claim.sub', '', true);
  BEGIN
    INSERT INTO public.users (id, name, tenant_id, roles, status) VALUES (k || 'S1', 'pl s1', t6, ARRAY['STAFF','global_admin'], 'ACTIVE');
    RAISE EXCEPTION 'FAIL s lowercase global_admin should take a seat (refused)';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  BEGIN
    INSERT INTO public.users (id, name, tenant_id, roles, status) VALUES (k || 'S2', 'pl s2', t6, ARRAY[' GLOBAL_ADMIN'], 'ACTIVE');
    RAISE EXCEPTION 'FAIL s spaced GLOBAL_ADMIN should take a seat (refused)';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  r := pg_temp.add_user(k || 'S3', t6, E'ACTIVE\t');
  IF r IS NULL OR r NOT LIKE '23514 PLAN_USER_LIMIT:%' THEN RAISE EXCEPTION 'FAIL s ACTIVE+tab should be refused, got %', r; END IF;
  r := pg_temp.add_user(k || 'S4', t6, E'ACTIVE\n');
  IF r IS NULL OR r NOT LIKE '23514 PLAN_USER_LIMIT:%' THEN RAISE EXCEPTION 'FAIL s ACTIVE+newline should be refused, got %', r; END IF;
  r := pg_temp.add_user(k || 'S5', t6, E'\r\n ac tive\t');
  IF r IS NULL OR r NOT LIKE '23514 PLAN_USER_LIMIT:%' THEN RAISE EXCEPTION 'FAIL s spaced active should be refused, got %', r; END IF;
  -- exact GLOBAL_ADMIN (any other roles with it) takes no seat
  INSERT INTO public.users (id, name, tenant_id, roles, status) VALUES (k || 'S6', 'pl s6', t6, ARRAY['STAFF','GLOBAL_ADMIN'], 'ACTIVE');
  -- rows already there (restore) are counted by the same rule
  PERFORM set_config('app.restoring', 'on', true);
  INSERT INTO public.users (id, name, tenant_id, roles, status) VALUES
    (k || 'S7', 'pl s7', t6, ARRAY['global_admin'], 'ACTIVE'),
    (k || 'S8', 'pl s8', t6, ARRAY['STAFF'], E'ACTIVE\t'),
    (k || 'S9', 'pl s9', t6, ARRAY['STAFF'], E'INACTIVE\n');
  PERFORM set_config('app.restoring', '', true);
  PERFORM pg_temp.eq('s counted (owner, global_admin, ACTIVE+tab)', public.shop_active_users(t6), 3);
  PERFORM pg_temp.eqt('s direct exact', public.user_takes_seat(t6, 'ACTIVE', NULL, ARRAY['GLOBAL_ADMIN'])::text, 'false');
  PERFORM pg_temp.eqt('s direct lower', public.user_takes_seat(t6, 'ACTIVE', NULL, ARRAY['global_admin'])::text, 'true');
  PERFORM pg_temp.eqt('s direct tab', public.user_takes_seat(t6, E'\tActive\n', NULL, ARRAY['STAFF'])::text, 'true');
  PERFORM pg_temp.eqt('s direct null status', public.user_takes_seat(t6, NULL, NULL, NULL)::text, 'true');
  PERFORM pg_temp.eqt('s direct inactive', public.user_takes_seat(t6, E'INACTIVE\t', NULL, NULL)::text, 'false');
  PERFORM set_config('request.jwt.claims', json_build_object('sub', u5, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', u5::text, true);
  ok := ok || 's: global_admin / " GLOBAL_ADMIN" / ACTIVE+tab / ACTIVE+newline refused at the cap and counted; exact GLOBAL_ADMIN takes no seat'::text;

  -- t. C: the index-friendly count gives the same answer as bill_month() over
  --    every row, for odd and edge dates, in all three sources, three months.
  INSERT INTO public.tenants (id, name, slug, plan, status) VALUES (t7, 'pl count ' || tag, 'pl-ct-' || tag, 'GROWTH', 'ACTIVE');
  mp := to_char(d::date - 1, 'YYYY-MM');
  dates := ARRAY[
    d || 'T00:00:00Z', to_char(d::date - 1, 'YYYY-MM-DD') || 'T20:00:00Z', to_char(d::date - 1, 'YYYY-MM-DD') || 'T18:00:00Z',
    to_char(dn::date - 1, 'YYYY-MM-DD') || 'T19:00:00Z', to_char(dn::date - 1, 'YYYY-MM-DD') || 'T18:00:00.123+00:00',
    d || 'T00:30:00+14:00', to_char(dn::date - 1, 'YYYY-MM-DD') || 'T23:30:00-15:00', d || 'T03:00:00+0530',
    d, to_char(dn::date - 1, 'YYYY-MM-DD'), to_char(d::date - 1, 'YYYY-MM-DD'), dn, d || 'T10:00:00', d || ' 23:59:59',
    ' ' || d, d || ' ', ' ' || d || 'T20:00:00Z',
    NULL, '', '   ', 'garbage', '31/12/2026', left(m, 4) || '-13-01', m || '-45T10:00:00Z', m || '-99', m || '-00',
    '0000-12-05', '9999-12-31T23:00:00-12:00', '2999-12-31T23:00:00-12:00', '1900-01-01T00:00:00+14:00', '1899-12-31', '3000-01-01'];
  PERFORM set_config('app.restoring', 'on', true);
  FOR i IN 1 .. array_length(dates, 1) LOOP
    ca := CASE i % 3 WHEN 0 THEN (d::timestamp AT TIME ZONE 'Asia/Kolkata') + interval '1 hour'
                     WHEN 1 THEN (d::timestamp AT TIME ZONE 'Asia/Kolkata') - interval '2 hours'
                     ELSE (dn::timestamp AT TIME ZONE 'Asia/Kolkata') + interval '1 hour' END;
    INSERT INTO public.sales (id, tenant_id, date, "totalAmount", "paidAmount", "paymentMethod", "paymentStatus", items, created_at)
    VALUES (k || 'TS' || i, t7, dates[i], 10, 10, 'CASH', 'PAID', '[]'::jsonb, ca);
    INSERT INTO public.invoices (id, tenant_id, invoice_number, invoice_date, created_at)
    VALUES (k || 'TI' || i, t7, 'PLT-T-' || tag || '-' || i, dates[i], ca);
    INSERT INTO public.estimates (id, tenant_id, estimate_number, doc_type, status, estimate_date, created_at)
    VALUES (k || 'TE' || i, t7, 'PLT-TE-' || tag || '-' || i, 'MANUAL_INVOICE', 'DRAFT', dates[i], ca);
  END LOOP;
  PERFORM set_config('app.restoring', '', true);
  f := '';
  FOREACH mm IN ARRAY ARRAY[mp, m, mn] LOOP
    want := (SELECT count(*) FROM public.sales s WHERE s.tenant_id = t7 AND s.deleted_at IS NULL AND public.bill_month(s.date, s.created_at) = mm)
          + (SELECT count(*) FROM public.invoices x WHERE x.tenant_id = t7 AND x.sale_id IS NULL AND x.deleted_at IS NULL AND public.bill_month(x.invoice_date, x.created_at) = mm)
          + (SELECT count(*) FROM public.estimates e WHERE e.tenant_id = t7 AND e.doc_type = 'MANUAL_INVOICE' AND e.deleted_at IS NULL AND public.bill_month(e.estimate_date, e.created_at) = mm);
    IF want = 0 THEN RAISE EXCEPTION 'FAIL t test data puts nothing in %', mm; END IF;
    PERFORM pg_temp.eq('t same answer ' || mm, public.shop_bill_usage(t7, mm), want);
    f := COALESCE(f, '') || mm || '=' || want || ' ';
  END LOOP;
  PERFORM pg_temp.eq('t every row in exactly one of the three months',
    public.shop_bill_usage(t7, mp) + public.shop_bill_usage(t7, m) + public.shop_bill_usage(t7, mn), 3 * array_length(dates, 1));
  ok := ok || ('t: ' || array_length(dates, 1) || ' dates x 3 sources, range+odd count = bill_month() count: ' || f)::text;

  -- u. D + skip: Pro (no bill limit) does not count; Growth shows what is left
  INSERT INTO public.tenants (id, name, slug, plan, status) VALUES (t8, 'pl pro ' || tag, 'pl-pr-' || tag, 'PRO', 'ACTIVE');
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (u8::text, 'pl pr owner', t8, ARRAY['OWNER']);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', u8, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', u8::text, true);
  j := public.get_plan_usage();
  PERFORM pg_temp.eqt('u pro bills_used not counted', j->>'bills_used', NULL);
  PERFORM pg_temp.eqt('u pro bills_left', j->>'bills_left', NULL);
  PERFORM pg_temp.eq('u pro users_left', (j->>'users_left')::int, 2);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', u, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', u::text, true);
  j := public.get_plan_usage();
  PERFORM pg_temp.eq('u growth bills_left', (j->>'bills_left')::int, 0);
  PERFORM pg_temp.eq('u growth bills_pct', (j->>'bills_pct')::int, 100);
  PERFORM pg_temp.eq('u growth users_left', (j->>'users_left')::int, 0);
  ok := ok || ('u: Pro answers without counting bills; Growth left/pct numbers; Free nulls (n): ' || j::text)::text;

  -- v. S1: only a deliberate INACTIVE frees a seat (Growth shop t9, owner = full)
  INSERT INTO public.tenants (id, name, slug, plan, status) VALUES (t9, 'pl s1 ' || tag, 'pl-s1-' || tag, 'GROWTH', 'ACTIVE');
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (u9::text, 'pl s1 owner', t9, ARRAY['OWNER']);
  PERFORM set_config('request.jwt.claims', '', true);
  PERFORM set_config('request.jwt.claim.sub', '', true);
  r := pg_temp.add_user(k || 'V1', t9, 'PENDING');
  IF r IS NULL OR r NOT LIKE '23514 PLAN_USER_LIMIT:%' THEN RAISE EXCEPTION 'FAIL v PENDING should take a seat, got %', r; END IF;
  r := pg_temp.add_user(k || 'V2', t9, '');
  IF r IS NULL OR r NOT LIKE '23514 PLAN_USER_LIMIT:%' THEN RAISE EXCEPTION 'FAIL v empty status should take a seat, got %', r; END IF;
  r := pg_temp.add_user(k || 'V3', t9, NULL);
  IF r IS NULL OR r NOT LIKE '23514 PLAN_USER_LIMIT:%' THEN RAISE EXCEPTION 'FAIL v NULL status should take a seat, got %', r; END IF;
  r := pg_temp.add_user(k || 'V4', t9, 'ACTIVE' || chr(8203));
  IF r IS NULL OR r NOT LIKE '23514 PLAN_USER_LIMIT:%' THEN RAISE EXCEPTION 'FAIL v ACTIVE+zero-width should take a seat, got %', r; END IF;
  r := pg_temp.add_user(k || 'V5', t9, chr(1040) || 'CTIVE');
  IF r IS NULL OR r NOT LIKE '23514 PLAN_USER_LIMIT:%' THEN RAISE EXCEPTION 'FAIL v Cyrillic A should take a seat, got %', r; END IF;
  r := pg_temp.add_user(k || 'V6', t9, E' inactive\t');
  PERFORM pg_temp.eqt('v spaced lowercase inactive takes no seat', r, NULL);
  r := pg_temp.set_status(k || 'V6', 'PENDING');
  IF r IS NULL OR r NOT LIKE '23514 PLAN_USER_LIMIT:%' THEN RAISE EXCEPTION 'FAIL v INACTIVE -> PENDING should be refused, got %', r; END IF;
  PERFORM pg_temp.eqt('v direct', public.user_takes_seat(t9, 'PENDING', NULL, NULL)::text || public.user_takes_seat(t9, '', NULL, NULL)::text
    || public.user_takes_seat(t9, NULL, NULL, NULL)::text || public.user_takes_seat(t9, E'IN ACTIVE', NULL, NULL)::text
    || public.user_takes_seat(t9, 'INACTIVE', now(), NULL)::text, 'truetruetruefalsefalse');
  PERFORM pg_temp.eq('v counted', public.shop_active_users(t9), 1);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', u5, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', u5::text, true);
  ok := ok || 'v: PENDING, empty, NULL, ACTIVE+zero-width, Cyrillic look-alike all take a seat (refused at the cap); only INACTIVE (any spacing/case) or deleted frees one'::text;

  -- w. C1: absurd years never raise; placed by created_at
  PERFORM pg_temp.eqt('w year 0', public.bill_month('0000-12-05', timestamptz '2026-03-10 00:00Z'), '2026-03');
  PERFORM pg_temp.eqt('w year 9999 zoned', public.bill_month('9999-12-31T23:00:00-12:00', timestamptz '2026-03-10 00:00Z'), '2026-03');
  PERFORM pg_temp.eqt('w crosses to 3000', public.bill_month('2999-12-31T23:00:00-12:00', timestamptz '2026-03-10 00:00Z'), '2026-03');
  PERFORM pg_temp.eqt('w crosses to 1899', public.bill_month('1900-01-01T00:00:00+14:00', timestamptz '2026-03-10 00:00Z'), '2026-03');
  PERFORM pg_temp.eqt('w sane unchanged', public.bill_month('1900-01-01', NULL) || public.bill_month('2999-12-31', NULL), '1900-012999-12');
  PERFORM pg_temp.eqt('w odd', public._bill_date_odd('0000-12-05')::text || public._bill_date_odd('9999-12-31T23:00:00-12:00')::text
    || public._bill_date_odd('2999-12-31T23:00:00-12:00')::text || public._bill_date_odd('2999-12-31')::text, 'truetruetruefalse');
  -- a guarded insert with such a date goes through (Growth shop t9 has room for bills)
  PERFORM set_config('request.headers', '{"x-bill-online":"1"}', true);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', u9, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', u9::text, true);
  -- (a SALE dated year 0000 is still refused by the existing ledger trigger
  -- post_sale_to_ledger, which casts date::date; that is outside this guard)
  INSERT INTO public.invoices (id, tenant_id, invoice_number, invoice_date) VALUES (k || 'W1', t9, 'PLW-' || tag, '0000-12-05');
  INSERT INTO public.sales (id, tenant_id, date, "totalAmount", "paidAmount", "paymentMethod", "paymentStatus", items)
  VALUES (k || 'W2', t9, '9999-12-31T23:00:00-12:00', 10, 10, 'CASH', 'PAID', '[]'::jsonb);
  PERFORM set_config('request.headers', '{}', true);
  PERFORM pg_temp.eq('w counted this month', public.shop_bill_usage(t9, m), 2);
  ok := ok || 'w: years 0000 / 9999 / edge-crossing zones placed by created_at, no exception, guarded insert OK'::text;

  -- x. E1: auth_login_by_email returns only facts a person cannot set
  INSERT INTO auth.users (id, instance_id, aud, role, email, raw_app_meta_data, raw_user_meta_data, last_sign_in_at, created_at, updated_at)
  VALUES (a1, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'pl-ours-' || tag || '@example.test',
          jsonb_build_object('pending_login_tenant', t9), '{}'::jsonb, NULL, now(), now()),
         (a2, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'pl-evil-' || tag || '@example.test',
          '{}'::jsonb, jsonb_build_object('tenant_id', t9, 'pending_login_tenant', t9), NULL, now(), now()),
         (a3, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'pl-used-' || tag || '@example.test',
          jsonb_build_object('pending_login_tenant', t9), '{}'::jsonb, now(), now() - interval '10 minutes', now());
  j := public.auth_login_by_email(upper('pl-ours-' || tag || '@example.test'));
  PERFORM pg_temp.eqt('x ours', (j->>'pending_login_tenant') || '|' || (j->>'has_profile') || '|' || COALESCE(j->>'last_sign_in_at', 'never'), t9::text || '|false|never');
  j := public.auth_login_by_email('pl-evil-' || tag || '@example.test');
  PERFORM pg_temp.eqt('x attacker: user metadata ignored', COALESCE(j->>'pending_login_tenant', 'none'), 'none');
  IF j ? 'tenant_id' OR j::text LIKE '%' || t9::text || '%' THEN RAISE EXCEPTION 'FAIL x user metadata leaked: %', j; END IF;
  j := public.auth_login_by_email('pl-used-' || tag || '@example.test');
  PERFORM pg_temp.eqt('x signed in once', (j->>'last_sign_in_at' IS NOT NULL)::text, 'true');
  -- N1: the age comes from the database clock; a fresh login reads < 120 s.
  PERFORM pg_temp.eqt('x old login age', ((j->>'age_seconds')::bigint BETWEEN 599 AND 660)::text, 'true');
  PERFORM pg_temp.eqt('x fresh login age', ((public.auth_login_by_email('pl-ours-' || tag || '@example.test')->>'age_seconds')::bigint < 120)::text, 'true');
  PERFORM set_config('app.restoring', 'on', true);
  INSERT INTO public.users (id, name, tenant_id, roles, status, deleted_at) VALUES (a1::text, 'pl x', t5, ARRAY['STAFF'], 'INACTIVE', now());
  PERFORM set_config('app.restoring', '', true);
  PERFORM pg_temp.eqt('x soft-deleted profile in another shop counts as a profile',
    public.auth_login_by_email('pl-ours-' || tag || '@example.test')->>'has_profile', 'true');
  ok := ok || 'x: auth_login_by_email gives APP marker, sign-in, profile (any shop, soft-deleted too), DB-clock age; never user metadata'::text;

  -- y. L3: the flags are not shop data: never in a backup, never touched by a restore
  PERFORM pg_temp.eqt('y excluded', ('plan_limit_overages' = ANY (public.shop_backup_excluded()))::text, 'true');
  PERFORM pg_temp.eqt('y not a backup table', EXISTS (SELECT 1 FROM public.shop_backup_tables() WHERE table_name = 'plan_limit_overages')::text, 'false');
  PERFORM pg_temp.eqt('y the rest of the list kept', (SELECT bool_and(x = ANY (public.shop_backup_excluded()))
      FROM unnest(ARRAY['users', 'processed_ops', 'restore_jobs', 'shop_backup_records', 'billing_refunds']) x)::text, 'true');
  -- An older file that still carries the table: restore_stage skips a table
  -- it does not restore (returns 0) instead of refusing the file.
  PERFORM pg_temp.eqt('y restore_stage skips unknown tables',
    (SELECT position('RETURN 0' in prosrc) > 0 AND position('t.mode = ''RESTORE''' in prosrc) > 0
       FROM pg_proc WHERE proname = 'restore_stage' AND pronamespace = 'public'::regnamespace)::text, 'true');
  PERFORM pg_temp.eqt('y missing-tables check ignores extras',
    cardinality(public._backup_missing_tables(2, ARRAY['sales', 'plan_limit_overages'], ARRAY['sales']))::text, '0');
  ok := ok || 'y: plan_limit_overages kept out of shop backups; an older file carrying it still restores'::text;

  RAISE EXCEPTION 'ALL OK (rolled back): %', array_to_string(ok, ' | ');
END
$t$;
