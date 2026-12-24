-- ==============================================================
-- desktop_send (20270254). One DO block ending in RAISE EXCEPTION, so nothing
-- persists. Before the migration is applied, run on DEV with it in front in the
-- same file (one transaction). Two copies at the same moment need two
-- connections: desktop_ops_two_at_once_local.sh.
-- ==============================================================
CREATE OR REPLACE FUNCTION pg_temp.eqt(p_label text, p_got text, p_want text) RETURNS void LANGUAGE plpgsql AS
$$ BEGIN IF p_got IS DISTINCT FROM p_want THEN RAISE EXCEPTION 'FAIL %: got [%] want [%]', p_label, p_got, p_want; END IF; END $$;
CREATE OR REPLACE FUNCTION pg_temp.as_user(p uuid) RETURNS void LANGUAGE sql AS $$
  SELECT set_config('request.jwt.claims', json_build_object('sub', p, 'role', 'authenticated')::text, true),
         set_config('request.jwt.claim.sub', p::text, true) $$;
CREATE OR REPLACE FUNCTION pg_temp.try(p_sql text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE v text; BEGIN EXECUTE p_sql INTO v; RETURN v; EXCEPTION WHEN OTHERS THEN RETURN SQLSTATE || ' ' || split_part(SQLERRM, ':', 1); END $$;

-- A kind of work for the test only: it writes a customer, then does what the body asks.
CREATE FUNCTION public._desktop_do_zz_test(p_ctx jsonb, p_body jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public' AS $$
BEGIN
  INSERT INTO public.clients (id, name, tenant_id)
  VALUES (p_body ->> 'id', p_body ->> 'name', (p_ctx ->> 'tenant_id')::uuid);
  IF p_body ? 'refuse' THEN RAISE EXCEPTION 'ZZ_NOT_ALLOWED: the test refuses' USING ERRCODE = 'check_violation'; END IF;
  IF p_body ? 'plain'  THEN RAISE EXCEPTION 'something else went wrong'; END IF;
  IF p_body ? 'busy'   THEN RAISE EXCEPTION 'lock timeout' USING ERRCODE = 'lock_not_available'; END IF;
  RETURN jsonb_build_object('ref_id', p_body ->> 'id', 'number', (p_ctx ->> 'prefix') || '/1', 'data', p_ctx,
    'flags', COALESCE(p_body -> 'flags', '[]'::jsonb));
END $$;
REVOKE ALL ON FUNCTION public._desktop_do_zz_test(jsonb, jsonb) FROM PUBLIC, anon, authenticated;

DO $t$
DECLARE
  tag text := substr(md5(gen_random_uuid()::text), 1, 6);
  ta uuid := gen_random_uuid(); tb uuid := gen_random_uuid();
  ua uuid := gen_random_uuid(); ub uuid := gen_random_uuid(); uo uuid := gen_random_uuid(); us uuid := gen_random_uuid();
  da uuid := gen_random_uuid(); db uuid := gen_random_uuid(); d2 uuid := gen_random_uuid();
  w jsonb; r jsonb; r2 jsonb; n int; v text;
BEGIN
  INSERT INTO public.tenants (id, name, slug) VALUES (ta, 'Desk A ' || tag, 'dk-a-' || tag), (tb, 'Desk B ' || tag, 'dk-b-' || tag);
  INSERT INTO public.users (id, name, tenant_id, roles, status) VALUES
    (ua::text, 'dk a', ta, ARRAY['OWNER'], 'ACTIVE'), (ub::text, 'dk b', tb, ARRAY['OWNER'], 'ACTIVE'),
    (uo::text, 'dk off', ta, ARRAY['STAFF'], 'INACTIVE'), (us::text, 'dk staff', ta, ARRAY['STAFF'], 'ACTIVE');
  INSERT INTO public._shop_devices (tenant_id, device_id, kind, prefix) VALUES (ta, da, 'DESKTOP', 'C1'), (ta, d2, 'DESKTOP', 'C2'), (tb, db, 'DESKTOP', 'C1');
  w := jsonb_build_object('op_id', 'op-' || tag || '-0001', 'kind', 'ZZ_TEST', 'device_id', da, 'staff_id', us,
    'client_at', now() - interval '3 days', 'offline', true, 'body', jsonb_build_object('id', 'c1-' || tag, 'name', 'One'));

  -- 1. done, with who and when
  PERFORM pg_temp.as_user(ua);
  r := public.desktop_send(w);
  PERFORM pg_temp.eqt('1 done', concat_ws(' ', r ->> 'ok', r ->> 'duplicate', r ->> 'ref_id', r ->> 'number', r ->> 'flags'), 'true false c1-' || tag || ' C1/1 []');
  PERFORM pg_temp.eqt('1 shop from the login', r -> 'data' ->> 'tenant_id', ta::text);
  SELECT concat_ws(' ', made_by = ua::text, staff_id = us::text, client_at = now() - interval '3 days', offline) INTO v FROM public.desktop_ops WHERE tenant_id = ta;
  PERFORM pg_temp.eqt('1 who and when', v, 't t t t');

  -- 2. sent twice: the same answer, nothing done again
  r2 := public.desktop_send(w);
  PERFORM pg_temp.eqt('2 repeat', concat_ws(' ', r2 ->> 'ok', r2 ->> 'duplicate', r2 ->> 'payload_differs'), 'true true false');
  PERFORM pg_temp.eqt('2 same answer', (r2 - 'duplicate' - 'payload_differs' - 'server_time')::text, (r - 'duplicate' - 'server_time')::text);
  -- sent again once online: still the same work
  PERFORM pg_temp.eqt('2 online flag', public.desktop_send(w || '{"offline": false}') ->> 'payload_differs', 'false');
  SELECT count(*) INTO n FROM public.clients WHERE tenant_id = ta;
  PERFORM pg_temp.eqt('2 one customer', n::text, '1');

  -- 3. the same id with other content: not applied, kept for the owner
  r := public.desktop_send(jsonb_set(w, '{body,name}', '"Two"'));
  PERFORM pg_temp.eqt('3', concat_ws(' ', r ->> 'duplicate', r ->> 'payload_differs', (SELECT name FROM public.clients WHERE id = 'c1-' || tag)), 'true true One');
  SELECT concat_ws(' ', kind, op_, nm) INTO v FROM (SELECT kind, e.op AS op_, payload -> 'body' ->> 'name' AS nm FROM public.till_bill_exceptions e WHERE tenant_id = ta) z;
  PERFORM pg_temp.eqt('3 list', v, 'DUPLICATE_DIFFERS ZZ_TEST Two');
  DELETE FROM public.till_bill_exceptions WHERE tenant_id = ta;

  -- 3b. the same id from another PC of the shop, even with the same content: never its success
  FOREACH v IN ARRAY ARRAY['One', 'Other'] LOOP
    r := public.desktop_send(jsonb_set(w, '{body,name}', to_jsonb(v)) || jsonb_build_object('device_id', d2));
    PERFORM pg_temp.eqt('3b ' || v, concat_ws(' ', r ->> 'ok', r ->> 'refused', r ->> 'code', r ? 'duplicate', r ? 'number', r ? 'ref_id'), 'false true OP_ID_OTHER_PC f f f');
  END LOOP;
  SELECT concat_ws(' ', count(*), min(kind), min(code), min(attempts), bool_and(device_id = d2), min(payload -> 'body' ->> 'name')) INTO v FROM public.till_bill_exceptions WHERE tenant_id = ta;
  PERFORM pg_temp.eqt('3b list', v, '1 REFUSED OP_ID_OTHER_PC 2 t Other');
  PERFORM pg_temp.eqt('3b first PC', public.desktop_send(w) ->> 'payload_differs', 'false');
  PERFORM pg_temp.eqt('3b still one customer', (SELECT count(*) FROM public.clients WHERE tenant_id = ta)::text, '1');
  DELETE FROM public.till_bill_exceptions WHERE tenant_id = ta;
  -- refused on one PC, then the id comes from another: the first one's work stays on the list, open
  r2 := w || jsonb_build_object('op_id', 'op-' || tag || '-003b', 'body', jsonb_build_object('id', 'c3b-' || tag, 'name', 'Mine', 'refuse', 1));
  PERFORM public.desktop_send(r2);
  r2 := r2 || jsonb_build_object('device_id', d2);
  PERFORM public.desktop_send(jsonb_set(r2, '{body,name}', '"Theirs"'));
  SELECT string_agg(concat_ws('/', payload -> 'body' ->> 'name', device_id = da, status, attempts), ' ' ORDER BY first_at, device_id = d2) INTO v FROM public.till_bill_exceptions WHERE tenant_id = ta;
  PERFORM pg_temp.eqt('3b both kept', v, 'Mine/t/OPEN/1 Theirs/f/OPEN/1');
  PERFORM pg_temp.eqt('3b theirs done', public.desktop_send(r2 #- '{body,refuse}') ->> 'duplicate', 'false');
  SELECT string_agg(concat_ws('/', device_id = da, status), ' ' ORDER BY device_id = d2) INTO v FROM public.till_bill_exceptions WHERE tenant_id = ta;
  PERFORM pg_temp.eqt('3b mine still open', v, 't/OPEN f/RESOLVED');
  DELETE FROM public.till_bill_exceptions WHERE tenant_id = ta;

  -- 4. refused: all of it undone, kept whole on the list; sent again and accepted
  w := w || jsonb_build_object('op_id', 'op-' || tag || '-0004', 'body', jsonb_build_object('id', 'c4-' || tag, 'name', 'Four', 'refuse', 1));
  r := public.desktop_send(w);
  PERFORM pg_temp.eqt('4', concat_ws(' ', r ->> 'ok', r ->> 'refused', r ->> 'code'), 'false true ZZ_NOT_ALLOWED');
  PERFORM public.desktop_send(w);
  SELECT concat_ws(' ', kind, code, attempts, status, payload = w, detail ->> 'made_by' = ua::text) INTO v FROM public.till_bill_exceptions WHERE tenant_id = ta;
  PERFORM pg_temp.eqt('4 list', v, 'REFUSED ZZ_NOT_ALLOWED 2 OPEN t t');
  SELECT count(*) INTO n FROM public.clients WHERE id = 'c4-' || tag;
  PERFORM pg_temp.eqt('4 nothing left', n::text || (SELECT count(*) FROM public.desktop_ops WHERE op_id = w ->> 'op_id'), '00');
  PERFORM pg_temp.eqt('4 owner sees it', public.till_exceptions_list() ->> 'refused_open', '1');
  w := w #- '{body,refuse}';
  PERFORM pg_temp.eqt('4 accepted', public.desktop_send(w) ->> 'duplicate', 'false');
  SELECT status INTO v FROM public.till_bill_exceptions WHERE tenant_id = ta;
  PERFORM pg_temp.eqt('4 closed', v, 'RESOLVED');
  w := w || jsonb_build_object('op_id', 'op-' || tag || '-004b', 'body', jsonb_build_object('id', 'c4b-' || tag, 'name', 'x', 'plain', 1));
  PERFORM pg_temp.eqt('4 no code', public.desktop_send(w) ->> 'code', 'SERVER_REFUSED');
  -- the database is busy: an error to send again, not a refusal
  w := w || jsonb_build_object('op_id', 'op-' || tag || '-004c', 'body', jsonb_build_object('id', 'c4c-' || tag, 'name', 'x', 'busy', 1));
  PERFORM pg_temp.eqt('4 busy', pg_temp.try(format('SELECT public.desktop_send(%L)', w)), '55P03 lock timeout');
  SELECT count(*) INTO n FROM public.till_bill_exceptions WHERE tenant_id = ta AND ref_id = w ->> 'op_id';
  PERFORM pg_temp.eqt('4 busy not listed', n::text, '0');
  DELETE FROM public.till_bill_exceptions WHERE tenant_id = ta;

  -- 5. flags: accepted, and on the list
  w := w || jsonb_build_object('op_id', 'op-' || tag || '-0005', 'staff_id', uo, 'client_at', now() - interval '61 days',
    'body', jsonb_build_object('id', 'c5-' || tag, 'name', 'Five', 'flags', '[{"kind": "ZZ_LOOK", "message": "look", "detail": {"by": 5}}]'::jsonb));
  r := public.desktop_send(w);
  PERFORM pg_temp.eqt('5', concat_ws(' ', r ->> 'ok', r ->> 'flags', (r -> 'data' ->> 'at')::timestamptz = now()), 'true ["STAFF_REMOVED", "TIME_NOT_KEPT", "ZZ_LOOK"] t');
  SELECT string_agg(concat_ws('/', kind, detail ->> 'ref_id', detail ->> 'by'), ' ' ORDER BY kind) INTO v FROM public.till_bill_exceptions WHERE tenant_id = ta;
  PERFORM pg_temp.eqt('5 list', v, format('STAFF_REMOVED/c5-%1$s TIME_NOT_KEPT/c5-%1$s ZZ_LOOK/c5-%1$s/5', tag));
  PERFORM pg_temp.eqt('5 repeat keeps flags', public.desktop_send(w) ->> 'flags', '["STAFF_REMOVED", "TIME_NOT_KEPT", "ZZ_LOOK"]');

  -- 6. two shops: the same id in each is two pieces of work; no reaching across
  PERFORM pg_temp.as_user(ub);
  w := jsonb_build_object('op_id', 'op-' || tag || '-0001', 'kind', 'ZZ_TEST', 'device_id', db, 'client_at', now(), 'offline', false,
    'tenant_id', ta, 'body', jsonb_build_object('id', 'b1-' || tag, 'name', 'B', 'tenant_id', ta));
  r := public.desktop_send(w);
  PERFORM pg_temp.eqt('6 own work', concat_ws(' ', r ->> 'ok', r ->> 'duplicate', (SELECT tenant_id = tb FROM public.clients WHERE id = 'b1-' || tag)), 'true false t');
  PERFORM pg_temp.eqt('6 their PC', public.desktop_send(w || jsonb_build_object('op_id', 'op-' || tag || '-006b', 'device_id', da)) ->> 'code', 'DESKTOP_DEVICE_UNKNOWN');
  PERFORM pg_temp.eqt('6 their staff', public.desktop_send(w || jsonb_build_object('op_id', 'op-' || tag || '-006c', 'staff_id', us)) ->> 'code', 'DESKTOP_STAFF_UNKNOWN');
  SELECT count(*) INTO n FROM public.till_bill_exceptions WHERE tenant_id = ta;
  PERFORM pg_temp.eqt('6 list of A untouched', n::text, '3');

  -- 7. a bad call is an error, not a refusal
  FOR v IN SELECT x FROM unnest(ARRAY['{"op_id": "short"}', '{"kind": "zz_test"}', '{"kind": "ZZ_TEST(x)"}', '{"device_id": "x"}',
      '{"client_at": "2026-12-24T10:00"}', '{"offline": "yes"}', '{"body": []}']) x LOOP
    PERFORM pg_temp.eqt('7 ' || v, pg_temp.try(format('SELECT public.desktop_send(%L)', w || v::jsonb)), '22023 DESKTOP_OP_INVALID');
  END LOOP;
  PERFORM pg_temp.eqt('7 kind', pg_temp.try(format('SELECT public.desktop_send(%L)', w || '{"kind": "NOT_YET"}')), '0A000 DESKTOP_KIND_UNKNOWN');
  PERFORM set_config('request.jwt.claims', '', true), set_config('request.jwt.claim.sub', '', true);
  PERFORM pg_temp.eqt('7 nobody', pg_temp.try(format('SELECT public.desktop_send(%L)', w)), '42501 Access denied');
  PERFORM pg_temp.as_user(uo);
  PERFORM pg_temp.eqt('7 off login', pg_temp.try(format('SELECT public.desktop_send(%L)', w)), '42501 Access denied');

  -- 8. restored after it was done: neither done twice nor called done
  PERFORM pg_temp.as_user(ub);
  INSERT INTO public.restore_jobs (id, tenant_id, created_by, status, source, applied_at) VALUES (gen_random_uuid(), tb, ub::text, 'APPLIED', 'FILE', now() - interval '1 hour');
  PERFORM pg_temp.eqt('8 before', public.desktop_send(w) ->> 'duplicate', 'true');
  UPDATE public.restore_jobs SET applied_at = now() + interval '1 second' WHERE tenant_id = tb;
  r := public.desktop_send(w);
  PERFORM pg_temp.eqt('8 after', concat_ws(' ', r ->> 'ok', r ->> 'code'), 'false RESTORED_SINCE');
  SELECT count(*) INTO n FROM public.clients WHERE tenant_id = tb;
  PERFORM pg_temp.eqt('8 not twice', n::text, '1');
  -- both tables stay out of backups; the check that refuses old backups never sees them
  SELECT count(*) INTO n FROM public.shop_backup_tables() WHERE table_name IN ('desktop_ops', 'till_bill_exceptions');
  PERFORM pg_temp.eqt('8 backup', n::text, '0');

  -- 9. no login reaches the table or the work functions; the till's list still takes its own
  SET LOCAL ROLE authenticated;
  PERFORM pg_temp.eqt('9 read', pg_temp.try('SELECT count(*) FROM public.desktop_ops'), '42501 permission denied for table desktop_ops');
  PERFORM pg_temp.eqt('9 work', left(pg_temp.try('SELECT public._desktop_do_zz_test(''{}'', ''{}'')'), 5), '42501');
  PERFORM pg_temp.eqt('9 send', pg_temp.try(format('SELECT public.desktop_send(%L) ->> ''ok''', w || jsonb_build_object('op_id', 'op-' || tag || '-0009', 'body', jsonb_build_object('id', 'b9-' || tag, 'name', 'B9')))), 'true');
  RESET ROLE;
  SET LOCAL ROLE anon;
  PERFORM pg_temp.eqt('9 anon', left(pg_temp.try(format('SELECT public.desktop_send(%L)', w)), 5), '42501');
  RESET ROLE;
  PERFORM public._till_flag(ta, 'SHIFT_CLOSE', 'x', NULL, NULL, NULL, 'SHIFT_DIFFERENCE', 'x', 'x', NULL, NULL);
  PERFORM pg_temp.eqt('9 bad word', left(pg_temp.try(format('SELECT public._till_flag(%L, ''lower'', ''x'', NULL, NULL, NULL, ''REFUSED'', ''x'', ''x'', NULL, NULL)', ta)), 5), '23514');

  RAISE EXCEPTION 'ALL OK (rolled back)';
END $t$;
