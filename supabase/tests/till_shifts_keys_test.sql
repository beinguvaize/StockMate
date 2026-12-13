-- ==============================================================
-- Till shifts, registration, spare key, status (20270185)
-- ==============================================================
-- Side-effect-free: one DO block that ends in RAISE EXCEPTION, so it always
-- rolls back ('ALL OK ...' or 'FAIL ...'). Builds throwaway shops. Run on DEV
-- after till_sales_test.sql's migration (20270184).
--
--   r  till_register: idempotent per till, next till gets the next prefix
--   s  till_status: 7 days on FREE, 30 on PRO; the till's series after a bill
--   h  shifts: open is idempotent; close with a bill still missing is
--      provisional; closing again after it arrives re-works the figures, goes
--      final and flags a counted/expected difference; unknown shift refused
--   k  spare key: only tkw1 envelopes go in (a raw key is refused by the
--      RPC and by the table); staff's till deposits (ready -> version-bound
--      store, idempotent by fingerprint, new key = new version, unknown till
--      refused); staff, an owner without a fresh sign-in and
--      another shop's owner cannot fetch; the owner with a fresh sign-in gets
--      every live version; 5 fetches an hour; revoke; every call logged; no
--      direct table access for signed-in logins
--   j  one signature each, anon cannot call, tables outside shop backups

CREATE OR REPLACE FUNCTION pg_temp.as_user(p_u uuid, p_fresh boolean DEFAULT false) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claims', (jsonb_build_object('sub', p_u, 'role', 'authenticated', 'aal', 'aal1')
    || CASE WHEN p_fresh THEN jsonb_build_object('amr', jsonb_build_array(jsonb_build_object(
              'method', 'password', 'timestamp', extract(epoch FROM now())::bigint - 60))) ELSE '{}'::jsonb END)::text, true);
  PERFORM set_config('request.jwt.claim.sub', p_u::text, true);
END $$;

CREATE OR REPLACE FUNCTION pg_temp.eq(p_label text, p_got anyelement, p_want anyelement) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF p_got IS DISTINCT FROM p_want THEN RAISE EXCEPTION 'FAIL %: got %, want %', p_label, p_got, p_want; END IF;
END $$;

DO $t$
DECLARE
  tag  text := substr(md5(gen_random_uuid()::text), 1, 6);
  k    text;
  t    uuid := gen_random_uuid(); u uuid := gen_random_uuid(); s uuid := gen_random_uuid();
  t2   uuid := gen_random_uuid(); u2 uuid := gen_random_uuid();
  w    uuid := gen_random_uuid();
  d1   uuid := gen_random_uuid(); d2 uuid := gen_random_uuid();
  sh   uuid := gen_random_uuid();
  fy   text;
  bat  text := to_char(now() - interval '1 hour', 'YYYY-MM-DD"T"HH24:MI:SSOF');
  r    jsonb;
  b3   jsonb;
  fp1  text := repeat('A', 43); fp2 text := repeat('B', 43);
  env1 text := 'tkw1.0a1b2c3d.' || repeat('n', 16) || '.' || repeat('c', 64);
  env2 text := 'tkw1.0a1b2c3d.' || repeat('m', 16) || '.' || repeat('d', 64);
  n    bigint;
  i    int;
  ok   text[] := ARRAY[]::text[];
BEGIN
  k := 'TK' || tag || '-';
  fy := right(public.current_indian_fy(((now() - interval '1 hour') AT TIME ZONE 'Asia/Kolkata')::date), 5);
  INSERT INTO public.tenants (id, name, slug, plan, status) VALUES (t, 'Till keys ' || tag, 'till-keys-' || tag, 'FREE', 'ACTIVE'),
                                                                   (t2, 'Till keys other ' || tag, 'till-keys-o-' || tag, 'PRO', 'ACTIVE');
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (u::text, 'owner', t, ARRAY['OWNER']), (s::text, 'staff', t, ARRAY['STAFF']),
                                                               (u2::text, 'other owner', t2, ARRAY['OWNER']);
  INSERT INTO public.business_profile (id, tenant_id, tax_mode) VALUES (k || 'BP', t, 'NONE');
  INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance, is_default) VALUES (k || 'CASH', t, 'Cash', 'CASH', 0, true);
  INSERT INTO public.inventory_locations (id, tenant_id, name, type) VALUES (w, t, 'W', 'WAREHOUSE');
  INSERT INTO public.products (id, tenant_id, name, "costPrice", "sellingPrice") VALUES (k || 'P1', t, 'thing', 5, 10);
  INSERT INTO public.inventory_balances (location_id, product_id, quantity, tenant_id) VALUES (w, k || 'P1', 100, t);

  -- ── r. registration ──────────────────────────────────────────────────────
  PERFORM pg_temp.as_user(s);
  r := public.till_register(d1, 'Till 1');
  PERFORM pg_temp.eq('r1 prefix', r->>'prefix', 'C1');
  r := public.till_register(d1, 'Till 1 again');
  PERFORM pg_temp.eq('r2 same till same prefix', r->>'prefix', 'C1');
  r := public.till_register(d2, 'Till 2');
  PERFORM pg_temp.eq('r3 next till', r->>'prefix', 'C2');
  PERFORM pg_temp.eq('r3 no key yet', (r->>'key_versions')::int, 0);
  ok := ok || 'r: register idempotent, C1 then C2'::text;

  -- ── s. status ────────────────────────────────────────────────────────────
  r := public.till_status(d1);
  PERFORM pg_temp.eq('s1 FREE days', (r->>'offline_days')::int, 7);
  PERFORM pg_temp.eq('s1 shop', r->'shop'->>'tax_mode', 'NONE');
  PERFORM pg_temp.eq('s1 staff not owner', r->'user'->>'is_owner', 'false');
  UPDATE public.tenants SET plan = 'PRO' WHERE id = t;
  r := public.till_status(d1);
  PERFORM pg_temp.eq('s2 PRO days', (r->>'offline_days')::int, 30);
  PERFORM pg_temp.eq('s2 prefix', r->'device'->>'prefix', 'C1');
  ok := ok || 's: status 7 days FREE, 30 PRO, shop settings, the till'::text;

  -- ── h. shifts ────────────────────────────────────────────────────────────
  r := public.till_shift_open(jsonb_build_object('shift_id', sh, 'device_id', d1, 'opened_at', bat, 'opening_cash', 1000, 'cashier_id', s));
  PERFORM pg_temp.eq('h1 open', r->>'duplicate', 'false');
  r := public.till_shift_open(jsonb_build_object('shift_id', sh, 'device_id', d1, 'opened_at', bat, 'opening_cash', 1000));
  PERFORM pg_temp.eq('h2 open again', r->>'duplicate', 'true');
  r := public.till_process_sale(jsonb_build_object('sale_id', k || 'S1', 'device_id', d1, 'bill_no', 'C1/' || fy || '/1', 'billed_at', bat,
    'shift_id', sh, 'lines', jsonb_build_array(jsonb_build_object('product_id', k || 'P1', 'qty', 15, 'unit_price', 10)),
    'payments', jsonb_build_array(jsonb_build_object('method', 'CASH', 'amount', 100), jsonb_build_object('method', 'UPI', 'amount', 50))));
  PERFORM pg_temp.eq('h3 bill 1', r->>'ok', 'true');
  r := public.till_process_sale(jsonb_build_object('sale_id', k || 'S2', 'device_id', d1, 'bill_no', 'C1/' || fy || '/2', 'billed_at', bat,
    'shift_id', sh, 'lines', jsonb_build_array(jsonb_build_object('product_id', k || 'P1', 'qty', 4, 'unit_price', 10)),
    'payments', jsonb_build_array(jsonb_build_object('method', 'CASH', 'amount', 40))));
  b3 := jsonb_build_object('sale_id', k || 'S3', 'device_id', d1, 'bill_no', 'C1/' || fy || '/3', 'billed_at', bat,
    'shift_id', sh, 'lines', jsonb_build_array(jsonb_build_object('product_id', k || 'P1', 'qty', 2, 'unit_price', 10)),
    'payments', jsonb_build_array(jsonb_build_object('method', 'CASH', 'amount', 20)));
  -- the till closes with 3 bills; the server has 2; the count matches the server's 2
  r := public.till_shift_close(jsonb_build_object('shift_id', sh, 'closed_at', now(), 'bills_on_till', 3,
    'counted', jsonb_build_object('CASH', 1140, 'UPI', 50), 'expected', jsonb_build_object('CASH', 1160, 'UPI', 50)));
  PERFORM pg_temp.eq('h4 provisional', r->>'provisional', 'true');
  PERFORM pg_temp.eq('h4 expected', r->'expected_server', '{"CASH": 1140, "UPI": 50}'::jsonb);
  PERFORM pg_temp.eq('h4 no difference', (SELECT count(*) FROM public.till_bill_exceptions WHERE tenant_id = t AND kind = 'SHIFT_DIFFERENCE'), 0::bigint);
  r := public.till_process_sale(b3);
  r := public.till_shift_close(jsonb_build_object('shift_id', sh, 'closed_at', now(), 'bills_on_till', 3,
    'counted', jsonb_build_object('CASH', 9999)));   -- a repeat: the count first sent stands
  PERFORM pg_temp.eq('h5 duplicate', r->>'duplicate', 'true');
  PERFORM pg_temp.eq('h5 final', r->>'provisional', 'false');
  PERFORM pg_temp.eq('h5 expected', r->'expected_server', '{"CASH": 1160, "UPI": 50}'::jsonb);
  PERFORM pg_temp.eq('h5 difference', r->'difference', '{"CASH": -20, "UPI": 0}'::jsonb);
  PERFORM pg_temp.eq('h5 flagged', (SELECT count(*) FROM public.till_bill_exceptions WHERE tenant_id = t AND kind = 'SHIFT_DIFFERENCE' AND status = 'OPEN'), 1::bigint);
  r := public.till_shift_close(jsonb_build_object('shift_id', gen_random_uuid(), 'closed_at', now(), 'counted', '{}'::jsonb));
  PERFORM pg_temp.eq('h6 unknown shift', r->>'code', 'TILL_SHIFT_UNKNOWN');
  ok := ok || 'h: open idempotent; close provisional with a bill missing; repeat goes final, keeps the count, flags -20 CASH; unknown refused'::text;

  -- ── k. the spare key ─────────────────────────────────────────────────────
  -- The till-key function wraps; here we play its part with made-up but
  -- well-formed envelopes (the database cannot tell them apart, by design).
  r := public.till_key_deposit(d1, fp1);
  PERFORM pg_temp.eq('k1 ready', r->>'ready', 'true');
  PERFORM pg_temp.eq('k1 next version', (r->>'next_version')::int, 1);
  PERFORM pg_temp.eq('k1 tenant for the binding', (r->>'tenant_id')::uuid, t);
  r := public.till_key_deposit(d1, fp1, 1, repeat('a', 64));
  PERFORM pg_temp.eq('k1 raw key refused', r->>'reason', 'not_wrapped');
  r := public.till_key_deposit(d1, fp1, 1, encode(sha256(convert_to(tag, 'UTF8')), 'base64'));
  PERFORM pg_temp.eq('k1 raw base64 key refused', r->>'reason', 'not_wrapped');
  PERFORM pg_temp.eq('k1 old plaintext signature gone', to_regprocedure('public.till_key_deposit(uuid,text,text)') IS NULL, true);
  r := public.till_key_deposit(d1, fp1, 2, env1);
  PERFORM pg_temp.eq('k1 wrong version', r->>'reason', 'version_conflict');
  r := public.till_key_deposit(d1, fp1, 1, env1);
  PERFORM pg_temp.eq('k1 deposit', r->>'version', '1');
  PERFORM pg_temp.eq('k1 stored is the envelope', (SELECT wrapped_key FROM public._till_key_escrow WHERE tenant_id = t AND device_id = d1 AND version = 1), env1);
  BEGIN
    INSERT INTO public._till_key_escrow (tenant_id, device_id, version, wrapped_key, key_fp, deposited_by)
    VALUES (t, d1, 99, encode(sha256(convert_to(tag, 'UTF8')), 'base64'), fp1, 'x');
    RAISE EXCEPTION 'FAIL k1: the table took a raw key';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  r := public.till_key_deposit(d1, fp1);
  PERFORM pg_temp.eq('k2 same again', r->>'duplicate', 'true');
  PERFORM pg_temp.eq('k2 same version', r->>'version', '1');
  r := public.till_key_deposit(d1, fp2);
  PERFORM pg_temp.eq('k3 new key ready', (r->>'next_version')::int, 2);
  r := public.till_key_deposit(d1, fp2, 2, env2);
  PERFORM pg_temp.eq('k3 new key new version', r->>'version', '2');
  r := public.till_key_deposit(gen_random_uuid(), fp1);
  PERFORM pg_temp.eq('k4 unknown till', r->>'reason', 'device_unknown');
  r := public.till_key_fetch(d1);
  PERFORM pg_temp.eq('k5 staff', r->>'reason', 'not_owner');
  PERFORM pg_temp.as_user(s, true);
  r := public.till_key_fetch(d1);
  PERFORM pg_temp.eq('k5 staff fresh sign-in', r->>'reason', 'not_owner');
  PERFORM pg_temp.as_user(u);
  r := public.till_key_fetch(d1);
  PERFORM pg_temp.eq('k6 owner not fresh', r->>'reason', 'reauth_required');
  PERFORM pg_temp.as_user(u2, true);
  r := public.till_key_fetch(d1);
  PERFORM pg_temp.eq('k7 other shop owner', r->>'reason', 'not_found');
  PERFORM pg_temp.as_user(u, true);
  r := public.till_key_fetch(d1);
  PERFORM pg_temp.eq('k8 owner fresh', r->>'ok', 'true');
  PERFORM pg_temp.eq('k8 newest first', (r->'keys'->0->>'version')::int || '/' || (r->'keys'->1->>'version')::int, '2/1');
  PERFORM pg_temp.eq('k8 envelope only', r->'keys'->1->>'wrapped_key', env1);
  PERFORM pg_temp.eq('k8 tenant for the binding', (r->>'tenant_id')::uuid, t);
  FOR i IN 1..4 LOOP r := public.till_key_fetch(d1); END LOOP;
  r := public.till_key_fetch(d1);
  PERFORM pg_temp.eq('k9 sixth fetch in the hour', r->>'reason', 'rate_limited');
  r := public.till_key_revoke(d1, 2);
  PERFORM pg_temp.eq('k10 revoke', r->>'ok', 'true');
  PERFORM pg_temp.eq('k10 live versions', (SELECT count(*) FROM public._till_key_escrow WHERE tenant_id = t AND revoked_at IS NULL), 1::bigint);
  n := (SELECT count(*) FROM public._till_key_escrow_log WHERE tenant_id = t);
  PERFORM pg_temp.eq('k11 every call logged (9 deposits, 9 fetches, 1 revoke)', n, 19::bigint);
  PERFORM pg_temp.eq('k11 refused and ready ones too', (SELECT count(*) FROM public._till_key_escrow_log WHERE tenant_id = t AND outcome <> 'ok'), 10::bigint);
  PERFORM pg_temp.eq('k11 no key material in the log', EXISTS (SELECT 1 FROM public._till_key_escrow_log l WHERE tenant_id = t
                       AND (l::text LIKE '%tkw1%' OR l::text LIKE '%' || fp1 || '%' OR l::text LIKE '%aaaaaaaa%')), false);
  PERFORM pg_temp.eq('k11 owner reads the log', jsonb_array_length(public.till_key_log_list()), 19);
  PERFORM pg_temp.as_user(s);
  BEGIN
    PERFORM public.till_key_log_list();
    RAISE EXCEPTION 'FAIL k12: staff read the key log';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  EXECUTE 'SET LOCAL ROLE authenticated';
  BEGIN
    n := (SELECT count(*) FROM public._till_key_escrow);
    RAISE EXCEPTION 'FAIL k13: a signed-in login read the key table';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  EXECUTE 'RESET ROLE';
  ok := ok || 'k: only envelopes accepted (raw and raw base64 refused, table CHECK refuses a raw key, old signature gone); deposit by staff''s till (ready, version check, idempotent by fingerprint, versions, unknown till refused); fetch returns envelopes only, only to the owner with a fresh sign-in; other shop not found; 5/hour; revoke; 19 calls logged incl. 10 not ok, none holding key material; no table access'::text;

  -- ── j. signatures, grants, backups ───────────────────────────────────────
  IF EXISTS (SELECT 1 FROM pg_proc WHERE pronamespace = 'public'::regnamespace
              AND proname IN ('till_shift_open', 'till_shift_close', 'till_register', 'till_key_deposit', 'till_key_fetch',
                              'till_key_revoke', 'till_key_log_list', 'till_status', 'register_device')
              GROUP BY proname HAVING count(*) > 1) THEN
    RAISE EXCEPTION 'FAIL j1: an overload exists';
  END IF;
  IF has_function_privilege('anon', 'public.till_key_fetch(uuid)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.till_shift_close(jsonb)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.till_status(uuid)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.till_key_deposit(uuid,text,integer,text)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public._till_key_log(uuid,uuid,text,integer,text)', 'EXECUTE') THEN
    RAISE EXCEPTION 'FAIL j2: grants too wide';
  END IF;
  IF EXISTS (SELECT 1 FROM public.shop_backup_tables()
              WHERE table_name IN ('till_shift_sessions', '_till_key_escrow', '_till_key_escrow_log', 'till_sales', 'till_bill_exceptions')) THEN
    RAISE EXCEPTION 'FAIL j3: till tables in shop backups';
  END IF;
  ok := ok || 'j: one signature each, anon cannot call, internals not granted, tables outside backups'::text;

  RAISE EXCEPTION 'ALL OK (rolled back, % checks): %', cardinality(ok), array_to_string(ok, ' || ');
END
$t$;
