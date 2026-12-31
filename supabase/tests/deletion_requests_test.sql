-- Deletion requests, stage 1 (20270308). One DO block ending in a RAISE ('ALL OK ...' or
-- 'FAIL ...'), so nothing persists. Throwaway shops and logins, addresses at example.test.
-- Local: deletion_requests_local.sh, which adds the two-connection part and the undo.
CREATE FUNCTION pg_temp.be(who uuid) RETURNS record LANGUAGE sql AS $$
  SELECT set_config('request.jwt.claim.sub', COALESCE(who::text, ''), true),
         set_config('request.jwt.claims', CASE WHEN who IS NULL THEN '{}' ELSE json_build_object('sub', who, 'role', 'authenticated')::text END, true) $$;
CREATE FUNCTION pg_temp.is(what text, got anyelement, want anyelement) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF got IS DISTINCT FROM want THEN RAISE EXCEPTION 'FAIL %: got %, want %', what, got, want; END IF; END $$;

DO $t$
DECLARE
  a uuid := gen_random_uuid(); b uuid := gen_random_uuid();
  o1 uuid := gen_random_uuid(); o2 uuid := gen_random_uuid(); st uuid := gen_random_uuid(); off_ uuid := gen_random_uuid();
  bo uuid := gen_random_uuid(); lone uuid := gen_random_uuid(); ph uuid := gen_random_uuid(); sup uuid := gen_random_uuid();
  op uuid := gen_random_uuid(); r jsonb; q text; role_ text; v text; n int; id_ uuid; id2 uuid; tk uuid; ok text[] := '{}';
  today date := (now() AT TIME ZONE 'Asia/Kolkata')::date; m jsonb; i int; ts timestamptz;
BEGIN
  INSERT INTO public.tenants (id, name, status) VALUES (a, 'Shop A account', 'ACTIVE'), (b, 'Shop B', 'SUSPENDED');
  INSERT INTO public.business_profile (id, tenant_id, name) VALUES ('del-test-a', a, 'Corner  Shop');
  INSERT INTO auth.users (id, email) VALUES (o1, 'one@example.test'), (o2, 'two@example.test'), (st, 'staff@example.test'),
    (off_, 'off@example.test'), (bo, 'bee@example.test'), (lone, 'lone@example.test'), (ph, NULL), (sup, 'support@example.test');
  INSERT INTO public.users (id, name, email, roles, status, tenant_id) VALUES
    (o1, 'Owner One', 'one@example.test', '{OWNER}', 'ACTIVE', a), (o2, 'Owner Two', 'two@example.test', '{OWNER}', 'ACTIVE', a),
    (st, 'Staff', 'staff@example.test', '{STAFF}', 'ACTIVE', a), (off_, 'Off', 'off@example.test', '{STAFF}', 'INACTIVE', a),
    (bo, 'Bee', 'bee@example.test', '{OWNER}', 'ACTIVE', b), (ph, 'Phone only', 'typed@example.test', '{STAFF}', 'ACTIVE', a),
    (sup, 'Support', 'support@example.test', '{GLOBAL_ADMIN}', 'ACTIVE', b);

  -- 1 rights
  FOREACH role_ IN ARRAY ARRAY['anon', 'authenticated'] LOOP
    FOREACH q IN ARRAY ARRAY['SELECT 1 FROM public.deletion_requests', 'SELECT 1 FROM public.deletion_mails', 'SELECT 1 FROM public.deletion_codes',
      'DELETE FROM public.deletion_requests', 'SELECT public.deletion_take_back_by_link(gen_random_uuid())', 'SELECT public._deletion_take_back(gen_random_uuid(), ''x'')',
      'SELECT public._deletion_ask(''x'', ''LOGIN'', NULL, gen_random_uuid(), ''APP'')', 'SELECT public.deletion_code_start(''a@example.test'', ''e'', ''i'', ''c'')',
      'SELECT public.deletion_code_confirm(gen_random_uuid(), ''e'', ''c'', ''LOGIN'', NULL, false)', 'SELECT public.deletion_mails_due(1)',
      'SELECT public.deletion_mail_result(1, true)', 'SELECT public.deletion_housekeeping()', 'SELECT public.deletion_cron_secret_ok(''x'')'] LOOP
      EXECUTE format('SET LOCAL ROLE %I', role_);
      BEGIN EXECUTE q; v := 'allowed'; EXCEPTION WHEN OTHERS THEN v := SQLSTATE; END;
      RESET ROLE;
      PERFORM pg_temp.is('1 ' || role_ || ' ' || q, v, '42501');
    END LOOP;
  END LOOP;
  FOREACH q IN ARRAY ARRAY['SELECT public.my_deletion_state()', 'SELECT public.take_back_deletion(gen_random_uuid())', 'SELECT public.request_deletion(''LOGIN'', gen_random_uuid())'] LOOP
    PERFORM pg_temp.be(NULL);
    SET LOCAL ROLE anon;
    BEGIN EXECUTE q; v := 'allowed'; EXCEPTION WHEN OTHERS THEN v := SQLSTATE; END; RESET ROLE;
    PERFORM pg_temp.is('1 anon ' || q, v, '42501');
    PERFORM pg_temp.be(off_);
    SET LOCAL ROLE authenticated;
    BEGIN EXECUTE q; v := 'allowed'; EXCEPTION WHEN OTHERS THEN v := SQLSTATE; END; RESET ROLE;
    IF q !~ 'take_back' OR v <> '42501' THEN PERFORM pg_temp.is('1 switched off ' || q, v, '42501'); END IF;
  END LOOP;
  SELECT count(*) INTO n FROM pg_class WHERE relnamespace = 'public'::regnamespace AND relname LIKE 'deletion\_%' AND relkind = 'r' AND relrowsecurity;
  PERFORM pg_temp.is('1 row security', n, 3);
  SELECT count(*) INTO n FROM (SELECT 1 FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname ~ 'deletion' GROUP BY proname HAVING count(*) > 1) x;
  PERFORM pg_temp.is('1 one signature each', n, 0);
  PERFORM pg_temp.is('1 outside shop backups', EXISTS (SELECT 1 FROM public.shop_backup_tables() WHERE table_name ~ 'deletion'), false);
  ok := ok || '1 rights'::text;

  -- 2 staff: only themselves; the owners are told; a repeat makes nothing new
  PERFORM pg_temp.be(st); SET LOCAL ROLE authenticated;
  r := public.request_deletion('SHOP', gen_random_uuid(), 'Corner Shop');
  PERFORM pg_temp.is('2 staff cannot ask for the shop', r->>'code', 'OWNER_ONLY');
  r := public.request_deletion('LOGIN', op);
  PERFORM pg_temp.is('2 asked', (r->>'ok') || (r->>'already'), 'truefalse');
  PERFORM pg_temp.is('2 due in 30 days', (r->'request'->>'due_on')::date, today + 30);
  id_ := (r->'request'->>'id')::uuid;
  PERFORM pg_temp.is('2 same press', public.request_deletion('LOGIN', op)->'request'->>'id', id_::text);
  PERFORM pg_temp.is('2 second press', public.request_deletion('LOGIN', gen_random_uuid())->'request'->>'id', id_::text);
  r := public.my_deletion_state();
  PERFORM pg_temp.is('2 staff state', (r->>'role') || (r->'login'->>'can_take_back') || (r->>'shop_name'), 'STAFFtrueCorner  Shop');
  RESET ROLE;
  SELECT string_agg(w, ',' ORDER BY w) INTO v FROM (SELECT CASE WHEN to_login IS NULL THEN 'us' WHEN to_login = o1::text THEN 'o1'
      WHEN to_login = o2::text THEN 'o2' WHEN to_login = st::text THEN 'st' ELSE '?' END AS w
    FROM public.deletion_mails WHERE request_id = id_ AND kind = 'ASKED') x;
  PERFORM pg_temp.is('2 told', v, 'o1,o2,st,us');
  PERFORM pg_temp.be(o1); SET LOCAL ROLE authenticated;
  r := public.my_deletion_state();
  PERFORM pg_temp.is('2 the owner sees it', (r->'staff'->0->>'asked_by_name') || (r->'staff'->0->>'can_take_back') || (r->>'shop' IS NULL)::text, 'Stafffalsetrue');
  PERFORM pg_temp.is('2 the owner cannot take it back', public.take_back_deletion(id_)->>'code', 'NOT_FOUND');
  RESET ROLE;
  ok := ok || '2 staff'::text;

  -- 3 the shop: the name, one request for two owners, staff not shown it, either owner takes it back
  PERFORM pg_temp.be(o1); SET LOCAL ROLE authenticated;
  FOREACH v IN ARRAY ARRAY['Other', '', NULL] LOOP
    PERFORM pg_temp.is('3 name ' || COALESCE(v, 'null'), public.request_deletion('SHOP', gen_random_uuid(), v)->>'code', 'SHOP_NAME');
  END LOOP;
  op := gen_random_uuid();
  r := public.request_deletion('SHOP', op, '  corner shop ', 'WEB');
  PERFORM pg_temp.is('3 asked', (r->>'ok') || (r->>'already'), 'truefalse');
  id2 := (r->'request'->>'id')::uuid;
  PERFORM pg_temp.be(o2);
  PERFORM pg_temp.is('3 the other owner gets the same one', public.request_deletion('SHOP', gen_random_uuid(), 'Shop A account')->'request'->>'id', id2::text);
  r := public.my_deletion_state();
  PERFORM pg_temp.is('3 the other owner sees it', (r->'shop'->>'asked_by_name') || (r->'shop'->>'mine') || (r->'shop'->>'can_take_back'), 'Owner Onefalsetrue');
  PERFORM pg_temp.be(st);
  PERFORM pg_temp.is('3 staff are not shown it', public.my_deletion_state()->>'shop', NULL::text);
  PERFORM pg_temp.is('3 staff cannot take it back', public.take_back_deletion(id2)->>'code', 'NOT_FOUND');
  PERFORM pg_temp.be(bo);
  PERFORM pg_temp.is('3 nor another shop''s owner', public.take_back_deletion(id2)->>'code', 'NOT_FOUND');
  PERFORM pg_temp.be(o2);
  PERFORM pg_temp.is('3 taken back', public.take_back_deletion(id2)->>'already', 'false');
  PERFORM pg_temp.is('3 twice is fine', public.take_back_deletion(id2)->>'already', 'true');
  RESET ROLE;
  SELECT string_agg(DISTINCT kind, ',') || count(*) INTO v FROM public.deletion_mails WHERE request_id = id2;
  PERFORM pg_temp.is('3 only "taken back" is still to be sent', v, 'TAKEN_BACK3');
  -- the first press arriving late, after the take back, starts nothing
  PERFORM pg_temp.be(o1);
  r := public.request_deletion('SHOP', op, 'Corner Shop');
  PERFORM pg_temp.is('3 a late repeat', (r->>'ok') || (r->>'code'), 'falseTAKEN_BACK');
  PERFORM pg_temp.is('3 the same press for the other kind', public.request_deletion('LOGIN', op)->>'code', 'USED');
  SELECT count(*) INTO n FROM public.deletion_requests WHERE tenant_id = a AND kind = 'SHOP' AND state = 'WAITING';
  PERFORM pg_temp.is('3 no new request', n, 0);
  -- and the mail link: no login, only while waiting
  id2 := (public.request_deletion('SHOP', gen_random_uuid(), 'Corner Shop')->'request'->>'id')::uuid;
  PERFORM pg_temp.is('3 by the link', public.deletion_take_back_by_link(id2)->>'already', 'false');
  PERFORM pg_temp.is('3 link to nothing', public.deletion_take_back_by_link(gen_random_uuid())->>'code', 'NOT_FOUND');
  id2 := (public.request_deletion('SHOP', gen_random_uuid(), 'Corner Shop')->'request'->>'id')::uuid;
  UPDATE public.deletion_requests SET state = 'CLOSED', closed_at = now(), erase_on = today + 7 WHERE id = id2;
  PERFORM pg_temp.is('3 closed is too late', public.deletion_take_back_by_link(id2)->>'code', 'TOO_LATE');
  r := public.request_deletion('SHOP', gen_random_uuid(), 'Corner Shop');
  PERFORM pg_temp.is('3 closed is not asked again', (r->>'ok') || (r->>'code'), 'falseCLOSED');
  UPDATE public.deletion_requests SET state = 'TAKEN_BACK', closed_at = NULL, erase_on = NULL, taken_back_at = now() WHERE id = id2;
  -- 5 a day for one person
  FOR i IN 1..2 LOOP PERFORM public.deletion_take_back_by_link((public.request_deletion('SHOP', gen_random_uuid(), 'Corner Shop')->'request'->>'id')::uuid); END LOOP;
  PERFORM pg_temp.is('3 the sixth in a day', public.request_deletion('SHOP', gen_random_uuid(), 'Corner Shop')->>'code', 'TOO_MANY');
  ok := ok || '3 shop, two owners'::text;

  -- 4 only the owner's own login; a shop on hold; no shop; support
  PERFORM pg_temp.be(o2);
  PERFORM pg_temp.is('4 one of two owners may go', public.request_deletion('LOGIN', gen_random_uuid())->>'ok', 'true');
  PERFORM pg_temp.be(o1);
  DELETE FROM public.deletion_requests WHERE asked_by = o1::text;
  PERFORM pg_temp.is('4 the one left may not', public.request_deletion('LOGIN', gen_random_uuid())->>'code', 'LAST_OWNER');
  PERFORM pg_temp.be(bo);
  PERFORM pg_temp.is('4 the only owner', public.request_deletion('LOGIN', gen_random_uuid())->>'code', 'LAST_OWNER');
  PERFORM pg_temp.is('4 a shop on hold can ask', public.request_deletion('SHOP', gen_random_uuid(), 'shop b')->>'ok', 'true');
  PERFORM pg_temp.be(lone);
  PERFORM pg_temp.is('4 no shop', public.my_deletion_state()->>'role', 'NO_SHOP');
  PERFORM pg_temp.is('4 a login without a shop', public.request_deletion('LOGIN', gen_random_uuid())->>'ok', 'true');
  PERFORM pg_temp.is('4 and no shop to ask for', public.request_deletion('SHOP', gen_random_uuid(), '')->>'code', 'OWNER_ONLY');
  PERFORM pg_temp.be(sup);
  PERFORM pg_temp.is('4 support, login', public.request_deletion('LOGIN', gen_random_uuid())->>'code', 'SUPPORT_LOGIN');
  PERFORM pg_temp.is('4 support, shop', public.request_deletion('SHOP', gen_random_uuid(), 'Shop B')->>'code', 'SUPPORT_LOGIN');
  ok := ok || '4 who may'::text;

  -- 5 the page's code: known and unknown answered alike
  PERFORM pg_temp.be(NULL);
  r := public.deletion_code_start('staff@example.test', 'h-staff', 'ip1', 'c-1');
  m := public.deletion_code_start('nobody@example.test', 'h-none', 'ip1', 'c-1');
  PERFORM pg_temp.is('5 known', (r->>'status') || (r->>'send'), 'oktrue');
  PERFORM pg_temp.is('5 unknown', (m->>'status') || (m->>'send'), 'okfalse');
  PERFORM pg_temp.is('5 same shape', (SELECT array_agg(k ORDER BY k) FROM jsonb_object_keys(r) k), (SELECT array_agg(k ORDER BY k) FROM jsonb_object_keys(m) k));
  PERFORM pg_temp.is('5 a minute, known', public.deletion_code_start('staff@example.test', 'h-staff', 'ip2', 'c-2')->>'status', 'minute');
  PERFORM pg_temp.is('5 a minute, unknown', public.deletion_code_start('nobody@example.test', 'h-none', 'ip2', 'c-2')->>'status', 'minute');
  tk := (m->>'ticket')::uuid;
  PERFORM pg_temp.is('5 unknown email, any code', public.deletion_code_confirm(tk, 'h-none', 'c-1', 'LOGIN', NULL)::text, '{"status": "wrong"}');
  tk := (r->>'ticket')::uuid;
  PERFORM pg_temp.is('5 wrong code', public.deletion_code_confirm(tk, 'h-staff', 'c-x', 'LOGIN', NULL)::text, '{"status": "wrong"}');
  PERFORM pg_temp.is('5 another email''s ticket', public.deletion_code_confirm(tk, 'h-none', 'c-1', 'LOGIN', NULL)::text, '{"status": "wrong"}');
  PERFORM pg_temp.is('5 staff and the shop', public.deletion_code_confirm(tk, 'h-staff', 'c-1', 'SHOP', 'Corner Shop')->>'code', 'OWNER_ONLY');
  PERFORM pg_temp.is('5 the one already waiting', public.deletion_code_confirm(tk, 'h-staff', 'c-1', 'LOGIN', NULL)->>'status', 'ok');
  SELECT count(*) INTO n FROM public.deletion_requests WHERE asked_by = st::text;
  PERFORM pg_temp.is('5 still one', n, 1);
  -- one code is for one request: not for the other kind, not after a take back
  DELETE FROM public.deletion_requests WHERE asked_by = o2::text;
  r := public.deletion_code_start('two@example.test', 'h-2', 'ip8', 'c-9'); tk := (r->>'ticket')::uuid;
  PERFORM pg_temp.is('5 two, login', public.deletion_code_confirm(tk, 'h-2', 'c-9', 'LOGIN', NULL)->>'status', 'ok');
  m := public.deletion_code_confirm(tk, 'h-2', 'c-9', 'SHOP', 'Corner Shop');
  PERFORM pg_temp.is('5 the same code for the shop', (m->>'status') || (m->>'code'), 'refusedUSED');
  PERFORM public.deletion_take_back_by_link(id) FROM public.deletion_requests WHERE op_id = tk;
  m := public.deletion_code_confirm(tk, 'h-2', 'c-9', 'LOGIN', NULL);
  PERFORM pg_temp.is('5 the same code after a take back', (m->>'status') || (m->>'code'), 'refusedTAKEN_BACK');
  tk := (SELECT ticket FROM public.deletion_codes WHERE email_hash = 'h-staff');
  -- too many tries, then the right code
  FOR i IN 1..3 LOOP PERFORM public.deletion_code_confirm(tk, 'h-staff', 'c-x', 'LOGIN', NULL); END LOOP;
  PERFORM pg_temp.is('5 after five wrong tries', public.deletion_code_confirm(tk, 'h-staff', 'c-1', 'LOGIN', NULL)->>'status', 'wrong');
  -- the link in the mail is not used up by a stranger's tries; good for a day; none for an unknown email
  PERFORM pg_temp.is('5 the link after five wrong tries', public.deletion_code_confirm(tk, NULL, NULL, 'LOGIN', NULL, true)->>'status', 'ok');
  UPDATE public.deletion_codes SET created_at = now() - interval '23 hours' WHERE ticket = tk;
  PERFORM pg_temp.is('5 the link the same day', public.deletion_code_confirm(tk, NULL, NULL, 'LOGIN', NULL, true)->>'status', 'ok');
  UPDATE public.deletion_codes SET created_at = now() - interval '24 hours 1 minute' WHERE ticket = tk;
  PERFORM pg_temp.is('5 the link after a day', public.deletion_code_confirm(tk, NULL, NULL, 'LOGIN', NULL, true)->>'status', 'wrong');
  PERFORM pg_temp.is('5 no link for an unknown email', public.deletion_code_confirm((SELECT ticket FROM public.deletion_codes WHERE email_hash = 'h-none'), NULL, NULL, 'LOGIN', NULL, true)->>'status', 'wrong');
  -- a switched-off login, and an owner whose name for the shop is put right; asked twice it is one request
  r := public.deletion_code_start('OFF@example.test ', 'h-off', 'ip3', 'c-3');
  PERFORM pg_temp.is('5 a switched-off login may go', public.deletion_code_confirm((r->>'ticket')::uuid, 'h-off', 'c-3', 'LOGIN', NULL)->>'status', 'ok');
  r := public.deletion_code_start('one@example.test', 'h-one', 'ip3', 'c-4'); tk := (r->>'ticket')::uuid;
  PERFORM pg_temp.is('5 owner, wrong name', public.deletion_code_confirm(tk, 'h-one', 'c-4', 'SHOP', 'Nope')->>'code', 'SHOP_NAME');
  m := public.deletion_code_confirm(tk, 'h-one', 'c-4', 'SHOP', 'corner shop');
  PERFORM pg_temp.is('5 owner', (m->>'status') || (m->>'shop_name') || (m->>'due_on'), 'okCorner  Shop' || (today + 30));
  PERFORM pg_temp.is('5 sent again', public.deletion_code_confirm(tk, 'h-one', 'c-4', 'SHOP', 'corner shop')::text, m::text);
  SELECT count(*), max(source) INTO n, v FROM public.deletion_requests WHERE asked_by = o1::text;
  PERFORM pg_temp.is('5 one request, from the page', n || v, '1PAGE');
  UPDATE public.deletion_codes SET created_at = now() - interval '11 minutes' WHERE ticket = tk;
  PERFORM pg_temp.is('5 after ten minutes', public.deletion_code_confirm(tk, 'h-one', 'c-4', 'SHOP', 'corner shop')->>'status', 'wrong');
  -- limits
  UPDATE public.deletion_codes SET created_at = now() - interval '2 hours';
  FOR i IN 1..4 LOOP
    PERFORM public.deletion_code_start('nobody@example.test', 'h-none', 'ip4', 'c');
    UPDATE public.deletion_codes SET created_at = now() - interval '2 hours';
  END LOOP;
  PERFORM pg_temp.is('5 five a day', public.deletion_code_start('nobody@example.test', 'h-none', 'ip4', 'c')->>'status', 'day');
  FOR i IN 1..10 LOOP PERFORM public.deletion_code_start('x' || i || '@example.test', 'h-x' || i, 'ip5', 'c'); END LOOP;
  PERFORM pg_temp.is('5 ten an hour from one connection', public.deletion_code_start('x11@example.test', 'h-x11', 'ip5', 'c')->>'status', 'connection');
  -- the day's total counts people, not mails: 40 logins asked for 5 times each do not close the page
  DELETE FROM public.deletion_codes;
  INSERT INTO public.deletion_codes (email_hash, ip_hash, code_hash, login_id) SELECT 'g' || g % 40, 'g' || g, 'c', 'x' || g % 40 FROM generate_series(1, 200) g;
  PERFORM pg_temp.is('5 a few logins many times', public.deletion_code_start('two@example.test', 'h-t1', 'ip6', 'c')->>'send', 'true');
  -- at the total the answer is the same for a known and an unknown email; only ours says a mail was held back
  DELETE FROM public.deletion_codes;
  INSERT INTO public.deletion_codes (email_hash, ip_hash, code_hash, login_id) SELECT 'g' || g, 'g' || g, 'c', CASE g WHEN 1 THEN o1::text ELSE 'x' || g END FROM generate_series(1, 200) g;
  r := public.deletion_code_start('two@example.test', 'h-two', 'ip6', 'c'); m := public.deletion_code_start('y@example.test', 'h-y', 'ip7', 'c');
  PERFORM pg_temp.is('5 total, known', (r->>'status') || (r->>'send') || (r->>'held'), 'okfalsetrue');
  PERFORM pg_temp.is('5 total, unknown', (m->>'status') || (m->>'send') || (m->>'held'), 'okfalsefalse');
  PERFORM pg_temp.is('5 total, one already counted today', public.deletion_code_start('one@example.test', 'h-one2', 'ip8', 'c')->>'send', 'true');
  -- many made-up emails do not slow a start: each question has its index
  INSERT INTO public.deletion_codes (email_hash, ip_hash, code_hash) SELECT md5(g::text), md5('i' || g), 'c' FROM generate_series(1, 60000) g;
  ANALYZE public.deletion_codes;
  ts := clock_timestamp();
  FOR i IN 1..50 LOOP PERFORM public.deletion_code_start('z@example.test', 'h-z' || i, 'ip-z' || i, 'c'); END LOOP;
  IF clock_timestamp() - ts > interval '0.5 seconds' THEN RAISE EXCEPTION 'FAIL 5 fifty starts over 60,000 rows took %', clock_timestamp() - ts; END IF;
  DELETE FROM public.deletion_codes WHERE email_hash NOT LIKE 'h-%';
  SELECT string_agg(to_jsonb(c)::text, '') INTO v FROM public.deletion_codes c;
  PERFORM pg_temp.is('5 no address is kept', v ~ '@', false);
  ok := ok || '5 page code and limits'::text;

  -- 6 mails: what is handed out, once, and gone when sent
  DELETE FROM public.deletion_mails; DELETE FROM public.deletion_requests;
  PERFORM pg_temp.be(ph);
  id_ := (public.request_deletion('LOGIN', gen_random_uuid())->'request'->>'id')::uuid;
  SELECT string_agg(to_jsonb(d)::text, '') INTO v FROM public.deletion_mails d;
  PERFORM pg_temp.is('6 no address, name or shop name is queued', v ~ '@|Phone|Corner|Owner', false);
  m := public.deletion_mails_due(20);
  PERFORM pg_temp.is('6 two owners and us; the login has no address', jsonb_array_length(m), 3);
  SELECT mails_failed INTO n FROM public.deletion_requests WHERE id = id_;
  PERFORM pg_temp.is('6 the one without an address is counted', n, 1);
  SELECT x INTO r FROM jsonb_array_elements(m) x WHERE x->>'to' = 'one@example.test';
  PERFORM pg_temp.is('6 to an owner', (r->>'mine') || (r->>'can_take_back') || (r->>'asked_by_name') || (r->>'shop_name'), 'falsefalsePhone onlyCorner  Shop');
  SELECT x INTO r FROM jsonb_array_elements(m) x WHERE (x->>'ours')::boolean;
  PERFORM pg_temp.is('6 our copy has no name', (SELECT string_agg(k, ',' ORDER BY k) FROM jsonb_object_keys(r) k), 'due_on,kind,mail_id,ours,request_id,request_kind');
  PERFORM pg_temp.is('6 held by one sender', jsonb_array_length(public.deletion_mails_due(20)), 0);
  PERFORM public.deletion_mail_result((r->>'mail_id')::bigint, true);
  SELECT count(*) INTO n FROM public.deletion_mails;
  PERFORM pg_temp.is('6 sent is gone', n, 2);
  SELECT min(id) INTO n FROM public.deletion_mails;
  PERFORM public.deletion_mail_result(n, false, 'Resend 422: "one@example.test" is <one@example.test>');
  SELECT last_error || (next_attempt_at - now())::text INTO v FROM public.deletion_mails WHERE id = n;
  PERFORM pg_temp.is('6 the reason without the address', v, 'Resend 422: "(address)" is <(address)>00:10:00');
  PERFORM pg_temp.is('6 not yet', jsonb_array_length(public.deletion_mails_due(20)), 0);
  UPDATE public.deletion_mails SET next_attempt_at = now(), claimed_at = now() - interval '6 minutes';
  PERFORM pg_temp.is('6 again, and one left by a dead sender', jsonb_array_length(public.deletion_mails_due(20)), 2);
  ok := ok || '6 mails'::text;

  -- 7 housekeeping
  DELETE FROM public.deletion_mails;
  PERFORM public.deletion_housekeeping();
  SELECT count(*) INTO n FROM public.deletion_mails; PERFORM pg_temp.is('7 30 days before: nothing', n, 0);
  UPDATE public.deletion_requests SET due_on = today + 7; PERFORM public.deletion_housekeeping(); PERFORM public.deletion_housekeeping();
  SELECT count(*), max(kind) INTO n, v FROM public.deletion_mails; PERFORM pg_temp.is('7 a week before, once', n || v, '4IN_7_DAYS');
  DELETE FROM public.deletion_mails; PERFORM public.deletion_housekeeping();
  SELECT count(*) INTO n FROM public.deletion_mails; PERFORM pg_temp.is('7 sent, not queued again', n, 0);
  UPDATE public.deletion_requests SET due_on = today + 1; PERFORM public.deletion_housekeeping(); PERFORM public.deletion_housekeeping();
  SELECT count(*), max(kind) INTO n, v FROM public.deletion_mails; PERFORM pg_temp.is('7 the day before, once', n || v, '4IN_1_DAY');
  UPDATE public.deletion_mails SET created_at = now() - interval '7 days'; UPDATE public.deletion_codes SET created_at = now() - interval '25 hours';
  PERFORM public.deletion_housekeeping();
  SELECT (SELECT count(*) FROM public.deletion_mails) || '/' || (SELECT count(*) FROM public.deletion_codes) || '/' || (SELECT mails_failed FROM public.deletion_requests) INTO v;
  PERFORM pg_temp.is('7 old mails counted, old codes gone', v, '0/0/5');
  PERFORM public.deletion_take_back_by_link(id_);
  UPDATE public.deletion_requests SET taken_back_at = now() - interval '89 days'; PERFORM public.deletion_housekeeping();
  SELECT count(*) INTO n FROM public.deletion_requests; PERFORM pg_temp.is('7 taken back: 89 days', n, 1);
  UPDATE public.deletion_requests SET taken_back_at = now() - interval '90 days'; PERFORM public.deletion_housekeeping();
  SELECT count(*) INTO n FROM public.deletion_requests; PERFORM pg_temp.is('7 taken back: 90 days', n, 0);
  SELECT count(*) INTO n FROM public.users WHERE tenant_id IN (a, b); PERFORM pg_temp.is('7 no login was touched', n, 7);
  ok := ok || '7 housekeeping'::text;

  RAISE EXCEPTION 'ALL OK % parts: %', array_length(ok, 1), array_to_string(ok, '; ');
END $t$;
