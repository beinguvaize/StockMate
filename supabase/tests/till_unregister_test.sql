-- ==============================================================
-- Take a PC out of the shop: till_unregister (20270268)
-- ==============================================================
-- One DO block that ends in RAISE EXCEPTION, so nothing persists ('ALL OK ...'
-- or 'FAIL ...'). Builds throwaway shops. Runs on a throwaway local Postgres 17
-- with till_unregister_local.sh.

CREATE OR REPLACE FUNCTION pg_temp.as_user(p_u uuid, p_minutes int DEFAULT NULL, p_aal text DEFAULT 'aal1') RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claims', (jsonb_build_object('sub', p_u, 'role', 'authenticated', 'aal', p_aal)
    || CASE WHEN p_minutes IS NOT NULL THEN jsonb_build_object('amr', jsonb_build_array(jsonb_build_object(
              'method', 'password', 'timestamp', extract(epoch FROM now())::bigint - 60 * p_minutes))) ELSE '{}'::jsonb END)::text, true);
  PERFORM set_config('request.jwt.claim.sub', p_u::text, true);
END $$;

CREATE OR REPLACE FUNCTION pg_temp.eq(p_label text, p_got anyelement, p_want anyelement) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF p_got IS DISTINCT FROM p_want THEN RAISE EXCEPTION 'FAIL %: got %, want %', p_label, p_got, p_want; END IF;
END $$;

DO $t$
DECLARE
  tag text := substr(md5(gen_random_uuid()::text), 1, 6);
  t   uuid := gen_random_uuid(); u uuid := gen_random_uuid(); s uuid := gen_random_uuid();
  t2  uuid := gen_random_uuid(); u2 uuid := gen_random_uuid();
  d1  uuid := gen_random_uuid(); d2 uuid := gen_random_uuid(); d uuid; ph uuid := gen_random_uuid();
  r   jsonb; r2 jsonb;
  w   text;
  n   int := 0;
  before text;
BEGIN
  INSERT INTO public.tenants (id, name, slug, plan, status) VALUES (t, 'Take out ' || tag, 'take-out-' || tag, 'PRO', 'ACTIVE'),
                                                                   (t2, 'Other ' || tag, 'take-out-o-' || tag, 'PRO', 'ACTIVE');
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (u::text, 'owner', t, ARRAY['OWNER']), (s::text, 'staff', t, ARRAY['STAFF']),
                                                               (u2::text, 'other owner', t2, ARRAY['OWNER']);
  PERFORM pg_temp.as_user(s);
  PERFORM pg_temp.eq('prefix 1', public.till_register(d1) ->> 'prefix', 'C1');
  PERFORM pg_temp.eq('prefix 2', public.till_register(d2) ->> 'prefix', 'C2');
  PERFORM public.register_device(ph, 'PHONE');
  INSERT INTO public._till_key_escrow (tenant_id, device_id, version, wrapped_key, key_fp, deposited_by)
  VALUES (t, d2, 1, 'tkw1.0a1b2c3d.' || repeat('n', 16) || '.' || repeat('c', 64), repeat('A', 43), s::text),
         (t, d1, 1, 'tkw1.0a1b2c3d.' || repeat('n', 16) || '.' || repeat('c', 64), repeat('A', 43), s::text);

  -- who may, and what a refusal says; none of them changes anything
  before := (SELECT string_agg(x::text, '|' ORDER BY x.prefix) FROM public._shop_devices x WHERE tenant_id = t);
  r := public.till_unregister(d2);
  PERFORM pg_temp.eq('staff', (r ->> 'reason') || (r ->> 'registered'), 'not_ownertrue');
  PERFORM pg_temp.as_user(s, 1);
  PERFORM pg_temp.eq('staff, fresh', public.till_unregister(d2) ->> 'reason', 'not_owner');
  PERFORM pg_temp.as_user(u);
  PERFORM pg_temp.eq('owner, no time of sign-in', public.till_unregister(d2) ->> 'reason', 'reauth_required');
  PERFORM pg_temp.as_user(u, 11);
  PERFORM pg_temp.eq('owner, 11 minutes', public.till_unregister(d2) ->> 'reason', 'reauth_required');
  PERFORM pg_temp.as_user(u, 1);
  PERFORM pg_temp.eq('a phone', public.till_unregister(ph) ->> 'reason', 'not_a_till');
  r := public.till_unregister(gen_random_uuid());
  PERFORM pg_temp.eq('unknown', (r ->> 'reason') || (r ->> 'registered'), 'device_unknownfalse');
  PERFORM pg_temp.eq('null', public.till_unregister(NULL) ->> 'reason', 'device_unknown');
  PERFORM pg_temp.as_user(u2, 1);
  r := public.till_unregister(d2);
  PERFORM pg_temp.eq('another shop''s owner', (r ->> 'reason') || (r ->> 'registered'), 'device_unknownfalse');
  PERFORM set_config('request.jwt.claims', '', true); PERFORM set_config('request.jwt.claim.sub', '', true);
  BEGIN
    PERFORM public.till_unregister(d2);
    RAISE EXCEPTION 'FAIL: nobody signed in, and it answered';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  PERFORM pg_temp.eq('refusals change nothing', (SELECT string_agg(x::text, '|' ORDER BY x.prefix) FROM public._shop_devices x WHERE tenant_id = t), before);

  -- each trace of work alone keeps it in
  PERFORM pg_temp.as_user(u, 1);
  FOREACH w IN ARRAY ARRAY['bill', 'shift', 'refused bill', 'refused shift', 'settled refusal', 'number', 'sale', 'payment', 'refund'] LOOP
    BEGIN
      CASE w
        WHEN 'bill' THEN INSERT INTO public.till_sales (sale_id, tenant_id, device_id, bill_no, offline, billed_at, booked_by, payload, payload_hash, server_total, server_tax, discount, booked_method)
                         VALUES ('S' || tag, t, d2, 'C2/26-27/1', false, now(), 'x', '{}', 'x', 1, 0, 0, 'CASH');
        WHEN 'shift' THEN INSERT INTO public.till_shift_sessions (id, tenant_id, device_id, opened_by, opened_at, opening_cash, open_payload)
                          VALUES (gen_random_uuid(), t, d2, 'x', now(), 0, '{}');
        WHEN 'refused bill' THEN INSERT INTO public.till_bill_exceptions (tenant_id, op, ref_id, device_id, kind) VALUES (t, 'SALE', 'x', d2, 'REFUSED');
        WHEN 'refused shift' THEN  -- the real function, with a sum that cannot be
          r := public.till_shift_open(jsonb_build_object('shift_id', gen_random_uuid(), 'device_id', upper(d2::text), 'opened_at', '2026-12-24T10:00:00+05:30', 'opening_cash', -1));
          PERFORM pg_temp.eq('the shift is refused', r ->> 'refused', 'true');
        WHEN 'settled refusal' THEN INSERT INTO public.till_bill_exceptions (tenant_id, op, ref_id, device_id, kind, status) VALUES (t, 'SALE', 'x', d2, 'REFUSED', 'RESOLVED');
        WHEN 'number' THEN INSERT INTO public.invoice_counters (tenant_id, series, fy, last_number) VALUES (t, 'BILL:C2', '2026-27', 3);
        WHEN 'sale' THEN INSERT INTO public.sales (id, tenant_id, device_id) VALUES ('S' || tag, t, d2);
        WHEN 'payment' THEN INSERT INTO public.client_payments (id, tenant_id, device_id) VALUES (gen_random_uuid(), t, d2);
        WHEN 'refund' THEN INSERT INTO public.client_refunds (id, tenant_id, device_id) VALUES (gen_random_uuid(), t, d2);
      END CASE;
      r := public.till_unregister(d2);
      IF r ->> 'reason' IS DISTINCT FROM 'has_entries' OR r ->> 'registered' <> 'true' THEN RAISE EXCEPTION 'FAIL %: %', w, r; END IF;
      n := n + 1;
      RAISE EXCEPTION USING ERRCODE = 'P0099', MESSAGE = 'undo';
    EXCEPTION WHEN SQLSTATE 'P0099' THEN NULL; END;
  END LOOP;
  PERFORM pg_temp.eq('kinds of work', n, 9);
  -- the other till's work does not count
  INSERT INTO public.till_shift_sessions (id, tenant_id, device_id, opened_by, opened_at, opening_cash, open_payload)
  VALUES (gen_random_uuid(), t, d1, 'x', now(), 0, '{}');
  INSERT INTO public.invoice_counters (tenant_id, series, fy, last_number) VALUES (t, 'BILL:C1', '2026-27', 3);

  -- taken out
  r := public.till_unregister(d2);
  PERFORM pg_temp.eq('taken out', (r - 'removed_at' - 'server_time')::text,
                     jsonb_build_object('ok', true, 'removed', true, 'duplicate', false, 'device_id', d2, 'prefix', 'C2')::text);
  PERFORM pg_temp.eq('its row stays, with who and when', (SELECT kind || prefix || removed_by FROM public._shop_devices WHERE device_id = d2 AND removed_at IS NOT NULL), 'REMOVEDC2' || u::text);
  PERFORM pg_temp.eq('its spare key is revoked, the other''s not',
    (SELECT string_agg((device_id = d2)::text || (revoked_at IS NOT NULL)::text, ',' ORDER BY device_id = d2) FROM public._till_key_escrow WHERE tenant_id = t), 'falsefalse,truetrue');

  -- the answer was lost: anybody of the shop gets it again, without a fresh sign-in
  PERFORM pg_temp.as_user(s);
  r2 := public.till_unregister(d2);
  PERFORM pg_temp.eq('again', (r2 ->> 'ok') || (r2 ->> 'duplicate') || (r2 ->> 'removed_at'), 'truetrue' || (r ->> 'removed_at'));
  -- also when something of it turns up later
  INSERT INTO public.till_bill_exceptions (tenant_id, op, ref_id, device_id, kind) VALUES (t, 'SALE', 'late', d2, 'REFUSED');
  PERFORM pg_temp.eq('again, with a late entry', public.till_unregister(d2) ->> 'ok', 'true');

  -- nothing takes it back, and nothing is taken from it
  BEGIN
    PERFORM public.till_register(d2);
    RAISE EXCEPTION 'FAIL: a removed till was registered again';
  EXCEPTION WHEN invalid_parameter_value THEN
    IF SQLERRM NOT LIKE 'DEVICE_INVALID:%' THEN RAISE; END IF;
  END;
  PERFORM pg_temp.eq('no shift', public.till_shift_open(jsonb_build_object('shift_id', gen_random_uuid(), 'device_id', d2,
    'opened_at', '2026-12-24T10:00:00+05:30', 'opening_cash', 0)) ->> 'code', 'TILL_DEVICE_UNKNOWN');
  PERFORM pg_temp.eq('no key', public.till_key_deposit(d2, repeat('B', 43)) ->> 'reason', 'device_unknown');
  PERFORM pg_temp.eq('no bill', public.till_process_sale(jsonb_build_object('sale_id', 'TILL-' || tag || '-0001', 'device_id', d2,
    'bill_no', 'C2/26-27/1', 'billed_at', '2026-12-24T10:00:00+05:30', 'offline', false,
    'lines', '[{"product_id":"p","qty":1,"unit_price":1,"gst_rate":0}]'::jsonb, 'payments', '[{"method":"CASH","amount":1}]'::jsonb)) ->> 'code', 'TILL_DEVICE_UNKNOWN');
  PERFORM pg_temp.eq('its status says so', public.till_status(d2) -> 'device' ->> 'kind', 'REMOVED');
  PERFORM pg_temp.eq('the other till is untouched', public.till_status(d1) -> 'device' ->> 'kind', 'DESKTOP');

  -- its key is not given out any more, the other till's is
  PERFORM pg_temp.as_user(u, 1);
  PERFORM pg_temp.eq('no key given out', public.till_key_fetch(d2) ->> 'reason', 'not_found');
  PERFORM pg_temp.eq('the other''s key', public.till_key_fetch(d1) ->> 'ok', 'true');

  -- an entry sent from it is saved without its name, however the name came
  FOREACH d IN ARRAY ARRAY[d1, d2] LOOP
    PERFORM set_config('request.headers', jsonb_build_object('x-bookledger-device', d)::text, true);
    INSERT INTO public.sales (id, tenant_id) VALUES ('H' || d, t);
    INSERT INTO public.client_payments (id, tenant_id) VALUES (d, t);
    PERFORM set_config('request.headers', '', true);
    INSERT INTO public.sales (id, tenant_id, device_id) VALUES ('W' || d, t, d);
  END LOOP;
  PERFORM pg_temp.eq('entries of the till that stayed', (SELECT count(*) FROM public.sales WHERE tenant_id = t AND device_id = d1)
    + (SELECT count(*) FROM public.client_payments WHERE tenant_id = t AND device_id = d1), 3::bigint);
  PERFORM pg_temp.eq('entries of the removed one are saved', (SELECT count(*) FROM public.sales WHERE id IN ('H' || d2, 'W' || d2) AND device_id IS NULL)
    + (SELECT count(*) FROM public.client_payments WHERE id = d2 AND device_id IS NULL), 3::bigint);

  PERFORM pg_temp.as_user(s);
  -- the prefix is never given out again
  d := gen_random_uuid();
  PERFORM pg_temp.eq('the next PC', public.till_register(d) ->> 'prefix', 'C3');
  PERFORM pg_temp.as_user(u, 700, 'aal2');
  PERFORM pg_temp.eq('second factor instead of a fresh sign-in', public.till_unregister(d) ->> 'ok', 'true');
  PERFORM pg_temp.eq('the last one removed, too', public.till_register(gen_random_uuid()) ->> 'prefix', 'C4');

  -- every try is written down
  PERFORM pg_temp.eq('log', (SELECT string_agg(DISTINCT outcome, ',' ORDER BY outcome) FROM public._till_key_escrow_log WHERE tenant_id = t AND action = 'unregister'),
                     'not_a_till,not_owner,ok,reauth_required');
  IF has_function_privilege('anon', 'public.till_unregister(uuid)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.request_device_id(uuid)', 'EXECUTE')
     OR has_table_privilege('authenticated', 'public._shop_devices', 'SELECT') THEN
    RAISE EXCEPTION 'FAIL: grants too wide';
  END IF;

  RAISE EXCEPTION 'ALL OK (rolled back)';
END
$t$;
