-- client_payment_edit_permission (20270238): who may edit / delete a client
-- payment, through the functions and by a direct UPDATE of the table (as the
-- role authenticated, so row security applies). Rolled back (the final
-- RAISE). DEV only.
--   owner, global admin, STAFF, SALES, Custom with clients.edit: ok
--   Custom without it, Custom with a malformed value, INVENTORY, DRIVER:
--   refused, hint NO_PERMISSION, payment unchanged
--   an off login, a login of another shop: 'Access denied' (the shop check,
--   no hint), payment unchanged
--   direct UPDATE (amount, soft delete, moving the row to another shop):
--   1 row where the functions say ok, 0 rows where they refuse; the move is
--   refused for everybody but a global admin
--   a cashier with Sales but no Clients 'edit' still saves, edits and voids
--   credit bills, and the payments re-spread
--   an old phone's upsert (1.5.47 to 1.7.38, INSERT ON CONFLICT DO UPDATE):
--   a new row goes in; a resend of a row that landed is refused (42501)
--   anon: a real call is refused (42501, no EXECUTE)
CREATE OR REPLACE FUNCTION pg_temp.as_user(p_user uuid) RETURNS void
LANGUAGE sql AS $$
  SELECT set_config('request.jwt.claims', json_build_object('sub', p_user, 'role', 'authenticated')::text, true),
         set_config('request.jwt.claim.sub', p_user::text, true);
$$;

CREATE OR REPLACE FUNCTION pg_temp.eqt(p_label text, p_got text, p_want text) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  IF p_got IS DISTINCT FROM p_want THEN
    RAISE EXCEPTION 'FAIL %: got % want %', p_label, p_got, p_want;
  END IF;
END $$;

-- One login: a fresh payment of 100, then edit it to 90 and delete it.
-- Returns 'edit <r> / delete <r>' where r is ok or hint|message, and the
-- payment as it stands.
CREATE OR REPLACE FUNCTION pg_temp.try(p_user uuid, p_tenant uuid, p_owner uuid, p_client text, p_pid text) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE e text; d text; v_hint text; v_msg text;
BEGIN
  PERFORM pg_temp.as_user(p_owner);
  PERFORM public.settle_client_payment(p_id => p_pid, p_tenant_id => p_tenant, p_client_id => p_client, p_amount => 100,
    p_date => '2026-12-11', p_method => 'CASH', p_notes => NULL, p_recorded_by => p_owner::text, p_bills => NULL);
  PERFORM pg_temp.as_user(p_user);
  BEGIN
    PERFORM public.edit_client_payment(p_tenant, p_pid, 90, 'CASH', '2026-12-11'::date, 'edited');
    e := 'ok';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_hint = PG_EXCEPTION_HINT, v_msg = MESSAGE_TEXT;
    e := COALESCE(NULLIF(v_hint, ''), '-') || '|' || v_msg;
  END;
  BEGIN
    PERFORM public.delete_client_payment(p_tenant, p_pid);
    d := 'ok';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_hint = PG_EXCEPTION_HINT, v_msg = MESSAGE_TEXT;
    d := COALESCE(NULLIF(v_hint, ''), '-') || '|' || v_msg;
  END;
  RETURN 'edit ' || e || ' / delete ' || d || ' / payment '
    || COALESCE((SELECT amount::numeric(12,2)::text || CASE WHEN deleted_at IS NULL THEN ' live' ELSE ' deleted' END
                   FROM public.client_payments WHERE id = p_pid), 'gone');
END $$;

-- One statement as the role authenticated (row security on): rows touched, or
-- the SQLSTATE of the refusal.
CREATE OR REPLACE FUNCTION pg_temp.rls(p_user uuid, p_sql text) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE n int; r text;
BEGIN
  PERFORM pg_temp.as_user(p_user);
  EXECUTE 'SET LOCAL ROLE authenticated';
  BEGIN
    EXECUTE p_sql;
    GET DIAGNOSTICS n = ROW_COUNT;
    r := n::text;
  EXCEPTION WHEN OTHERS THEN r := SQLSTATE;
  END;
  EXECUTE 'RESET ROLE';
  RETURN r;
END $$;

-- Direct writes on a fresh payment: amount / soft delete / move to p_other.
CREATE OR REPLACE FUNCTION pg_temp.direct(p_user uuid, p_tenant uuid, p_owner uuid, p_client text, p_pid text, p_other uuid) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE a text; d text; m text;
BEGIN
  PERFORM pg_temp.as_user(p_owner);
  PERFORM public.settle_client_payment(p_id => p_pid, p_tenant_id => p_tenant, p_client_id => p_client, p_amount => 100,
    p_date => '2026-12-11', p_method => 'CASH', p_notes => NULL, p_recorded_by => p_owner::text, p_bills => NULL);
  a := pg_temp.rls(p_user, format('UPDATE public.client_payments SET amount = 90 WHERE id = %L', p_pid));
  m := 'not tried';
  IF p_other IS NOT NULL THEN
    m := pg_temp.rls(p_user, format('UPDATE public.client_payments SET tenant_id = %L WHERE id = %L', p_other, p_pid));
  END IF;
  d := pg_temp.rls(p_user, format('UPDATE public.client_payments SET deleted_at = now() WHERE id = %L', p_pid));
  RETURN format('direct amount %s, delete %s, move %s', a, d, m);
END $$;

-- What a cashier's bill work does to the client's payments: every live
-- payment and how it is spread, and the bills.
CREATE OR REPLACE FUNCTION pg_temp.spread(p_client text, p_k text) RETURNS text
LANGUAGE sql AS $$
  SELECT COALESCE((SELECT string_agg(amount::numeric(12,2)::text || '=>' || replace(COALESCE(allocated_to::text, '-'), p_k, ''), ' ; ' ORDER BY amount, id)
            FROM public.client_payments WHERE client_id = p_client AND deleted_at IS NULL), 'none')
      || ' owed ' || (SELECT outstanding_balance::numeric(12,2)::text FROM public.clients WHERE id = p_client);
$$;

CREATE OR REPLACE FUNCTION pg_temp.cashier(p_user uuid, p_tenant uuid, p_client text, p_client2 text, k text) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE r text := ''; s text; v_sql text; n int := 0;
BEGIN
  FOREACH v_sql IN ARRAY ARRAY[
    format('SELECT public.process_sale(p_id => %L, p_shop_id => %L, p_items => ''[]''::jsonb, p_total_amount => 500, p_payment_method => ''CREDIT'', p_payment_status => ''UNPAID'', p_date => ''2026-12-09'', p_user_id => %L, p_tenant_id => %L, p_paid_amount => 0)', k||'K1', p_client, p_user, p_tenant),
    format('SELECT public.process_sale(p_id => %L, p_shop_id => %L, p_items => ''[]''::jsonb, p_total_amount => 1000, p_payment_method => ''CREDIT'', p_payment_status => ''PARTIAL'', p_date => ''2026-12-10'', p_user_id => %L, p_tenant_id => %L, p_paid_amount => 300)', k||'K2', p_client, p_user, p_tenant),
    format('SELECT public.edit_sale(p_id => %L, p_items => ''[]''::jsonb, p_total_amount => 200, p_payment_method => ''CREDIT'', p_payment_status => ''UNPAID'', p_paid_amount => NULL, p_date => ''2026-12-09'', p_shop_id => %L, p_user_id => %L, p_tenant_id => %L)', k||'K1', p_client, p_user, p_tenant),
    format('SELECT public.void_sale(%L, ''test'', %L::uuid)', k||'K1', p_user),
    format('SELECT public.process_sale(p_id => %L, p_shop_id => %L, p_items => ''[]''::jsonb, p_total_amount => 100, p_payment_method => ''CASH'', p_payment_status => ''PARTIAL'', p_date => ''2026-12-09'', p_user_id => %L, p_tenant_id => %L, p_paid_amount => 30)', k||'N1', p_client2, p_user, p_tenant),
    format('SELECT public.settle_sale_payment(p_sale_id => %L, p_amount => 50, p_tenant_id => %L, p_method => ''CASH'', p_date => ''2026-12-10''::date)', k||'N1', p_tenant),
    format('SELECT public.edit_sale(p_id => %L, p_items => ''[]''::jsonb, p_total_amount => 40, p_payment_method => ''CASH'', p_payment_status => ''PAID'', p_paid_amount => 40, p_date => ''2026-12-09'', p_shop_id => %L, p_user_id => %L, p_tenant_id => %L)', k||'N1', p_client2, p_user, p_tenant),
    format('SELECT public.void_sale(%L, ''test'', %L::uuid)', k||'N1', p_user)
  ] LOOP
    n := n + 1;
    s := pg_temp.rls(p_user, v_sql);
    r := r || E'\n      ' || (ARRAY['credit 500', 'credit 1000, 300 at counter', 'edit 500 to 200', 'void it',
                 'cash bill 100, 30 paid', 'receipt 50 on it', 'edit it to 40', 'void it'])[n]
         || ': ' || CASE s WHEN '1' THEN 'ok' ELSE s END || ' | ' || pg_temp.spread(CASE WHEN n <= 4 THEN p_client ELSE p_client2 END, k);
  END LOOP;
  RETURN r;
END $$;

DO $t$
DECLARE
  tag text := substr(md5(gen_random_uuid()::text), 1, 6);
  t uuid := gen_random_uuid(); t2 uuid := gen_random_uuid();
  uo uuid := gen_random_uuid(); ua uuid := gen_random_uuid(); us uuid := gen_random_uuid();
  usa uuid := gen_random_uuid(); ucy uuid := gen_random_uuid(); ucn uuid := gen_random_uuid();
  ucm uuid := gen_random_uuid(); ui uuid := gen_random_uuid(); ud uuid := gen_random_uuid();
  uoff uuid := gen_random_uuid(); ux uuid := gen_random_uuid(); uk uuid := gen_random_uuid();
  uid uuid; who text; want text; i int := 0;
  k text; ok text[] := '{}'; v text; ref_ok text; ref_no text;
BEGIN
  ALTER TABLE public.users DROP CONSTRAINT IF EXISTS users_status_allowed;  -- 20270248: this test stores other spellings; rolled back
  PERFORM set_config('lock_timeout', '10s', true);
  k := 'PE' || tag || '-';
  INSERT INTO public.tenants (id, name, slug) VALUES (t, 'perm test ' || tag, 'pe-test-' || tag),
                                                     (t2, 'perm test other ' || tag, 'pe-test2-' || tag);
  INSERT INTO public.users (id, name, tenant_id, roles, permissions, status) VALUES
    (uo::text,  'owner',    t,  ARRAY['OWNER'],        '{}'::jsonb, NULL),
    (ua::text,  'admin',    t2, ARRAY['GLOBAL_ADMIN'], '{}'::jsonb, NULL),
    (us::text,  'staff',    t,  ARRAY['STAFF'],        '{}'::jsonb, NULL),
    (usa::text, 'sales',    t,  ARRAY['SALES'],        '{}'::jsonb, NULL),
    (ucy::text, 'custom y', t,  ARRAY['CUSTOM'],       '{"clients": {"view": true, "edit": true}}'::jsonb, NULL),
    (ucn::text, 'custom n', t,  ARRAY['CUSTOM'],       '{"clients": {"view": true, "edit": false}}'::jsonb, NULL),
    (ucm::text, 'custom m', t,  ARRAY['CUSTOM'],       '{"clients": {"edit": "yes"}}'::jsonb, NULL),
    (ui::text,  'inventory',t,  ARRAY['INVENTORY'],    '{"clients": {"edit": true}}'::jsonb, NULL),
    (ud::text,  'driver',   t,  ARRAY['DRIVER'],       '{}'::jsonb, NULL),
    (uoff::text,'off owner',t,  ARRAY['OWNER'],        '{}'::jsonb, 'inactive'),
    (ux::text,  'other',    t2, ARRAY['OWNER'],        '{}'::jsonb, NULL),
    (uk::text,  'cashier',  t,  ARRAY['CUSTOM'],       '{"sales": {"view": true, "create": true, "edit": true}, "clients": {"view": true}}'::jsonb, NULL);
  PERFORM pg_temp.as_user(uo);
  INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance, is_default) VALUES
    (k || 'CASH', t, 'Cash', 'CASH', 0, true);
  INSERT INTO public.clients (id, tenant_id, name) VALUES (k || 'C', t, 'client'), (k || 'C2', t, 'client two'), (k || 'C3', t, 'client three'), (k || 'C4', t, 'client four');

  ref_ok := 'edit ok / delete ok / payment 90.00 deleted';
  ref_no := 'edit NO_PERMISSION|Access denied / delete NO_PERMISSION|Access denied / payment 100.00 live';
  v := pg_temp.try(uo,  t, uo, k || 'C', k || 'P1');  PERFORM pg_temp.eqt('owner', v, ref_ok);       ok := ok || ('owner          : ' || v);
  v := pg_temp.try(ua,  t, uo, k || 'C', k || 'P2');  PERFORM pg_temp.eqt('admin', v, ref_ok);       ok := ok || ('global admin   : ' || v);
  v := pg_temp.try(us,  t, uo, k || 'C', k || 'P3');  PERFORM pg_temp.eqt('staff', v, ref_ok);       ok := ok || ('STAFF          : ' || v);
  v := pg_temp.try(usa, t, uo, k || 'C', k || 'P4');  PERFORM pg_temp.eqt('sales', v, ref_ok);       ok := ok || ('SALES          : ' || v);
  v := pg_temp.try(ucy, t, uo, k || 'C', k || 'P5');  PERFORM pg_temp.eqt('custom y', v, ref_ok);    ok := ok || ('Custom + edit  : ' || v);
  v := pg_temp.try(ucn, t, uo, k || 'C', k || 'P6');  PERFORM pg_temp.eqt('custom n', v, ref_no);    ok := ok || ('Custom no edit : ' || v);
  v := pg_temp.try(ucm, t, uo, k || 'C', k || 'P7');  PERFORM pg_temp.eqt('custom m', v, ref_no);    ok := ok || ('Custom "yes"   : ' || v);
  v := pg_temp.try(ui,  t, uo, k || 'C', k || 'P8');  PERFORM pg_temp.eqt('inventory', v, ref_no);   ok := ok || ('INVENTORY      : ' || v);
  v := pg_temp.try(ud,  t, uo, k || 'C', k || 'P9');  PERFORM pg_temp.eqt('driver', v, ref_no);      ok := ok || ('DRIVER         : ' || v);
  v := pg_temp.try(uoff,t, uo, k || 'C', k || 'P10'); PERFORM pg_temp.eqt('off login', v, 'edit -|Access denied / delete -|Access denied / payment 100.00 live'); ok := ok || ('off login      : ' || v);
  v := pg_temp.try(ux,  t, uo, k || 'C', k || 'P11');
  PERFORM pg_temp.eqt('other shop', v, 'edit -|Access denied / delete -|Access denied / payment 100.00 live');
  ok := ok || ('other shop     : ' || v);

  -- the same logins, writing the table directly
  FOR uid, who, want IN SELECT * FROM (VALUES
      (uo,   'owner          ', 'direct amount 1, delete 1, move 42501'),
      (us,   'STAFF          ', 'direct amount 1, delete 1, move 42501'),
      (usa,  'SALES          ', 'direct amount 1, delete 1, move 42501'),
      (ucy,  'Custom + edit  ', 'direct amount 1, delete 1, move 42501'),
      (ucn,  'Custom no edit ', 'direct amount 0, delete 0, move 0'),
      (ucm,  'Custom "yes"   ', 'direct amount 0, delete 0, move 0'),
      (ui,   'INVENTORY      ', 'direct amount 0, delete 0, move 0'),
      (ud,   'DRIVER         ', 'direct amount 0, delete 0, move 0'),
      (uoff, 'off login      ', 'direct amount 0, delete 0, move 0'),
      (ux,   'other shop     ', 'direct amount 0, delete 0, move 0')) x(a, b, c) LOOP
    i := i + 1;
    -- the move: row security says 42501; with 20270241 its trigger refuses first (22023)
    v := replace(pg_temp.direct(uid, t, uo, k || 'C', k || 'D' || i, t2), 'move 22023', 'move 42501');
    PERFORM pg_temp.eqt('direct ' || who, v, want);
    ok := ok || (who || ': ' || v);
  END LOOP;
  v := pg_temp.direct(ua, t, uo, k || 'C', k || 'D0', NULL);
  PERFORM pg_temp.eqt('direct admin', v, 'direct amount 1, delete 1, move not tried');
  ok := ok || ('global admin   : ' || v);

  -- a cashier without Clients 'edit': bills still re-spread the payments
  v := pg_temp.cashier(uk, t, k || 'C2', k || 'C3', k);
  PERFORM pg_temp.eqt('cashier refusals', (v ~ ': [0-9A-Z]{5} \|')::text, 'false');
  ok := ok || ('cashier (Sales, no Clients edit):' || v);

  -- the old phone's upsert, as that cashier
  v := format('INSERT INTO public.client_payments (id, tenant_id, client_id, amount, payment_method, date) VALUES (%L, %L, %L, 10, ''CASH'', ''2026-12-11'')'
           || ' ON CONFLICT (id) DO UPDATE SET amount = EXCLUDED.amount, client_id = EXCLUDED.client_id', k || 'UP', t, k || 'C4');
  ref_ok := pg_temp.rls(uk, v); ref_no := pg_temp.rls(uk, v);
  ok := ok || format('old phone upsert, cashier: first %s, resend %s', ref_ok, ref_no);
  PERFORM pg_temp.eqt('upsert first', ref_ok, '1');
  PERFORM pg_temp.eqt('upsert resend', ref_no, '42501');
  PERFORM pg_temp.eqt('upsert resend, owner', pg_temp.rls(uo, v), '1');

  -- anon: no EXECUTE on either function
  PERFORM pg_temp.eqt('anon edit', has_function_privilege('anon', 'public.edit_client_payment(uuid,text,numeric,text,date,text)', 'EXECUTE')::text, 'false');
  PERFORM pg_temp.eqt('anon delete', has_function_privilege('anon', 'public.delete_client_payment(uuid,text)', 'EXECUTE')::text, 'false');
  EXECUTE 'SET LOCAL ROLE anon';
  BEGIN
    PERFORM public.delete_client_payment(t, k || 'P11');
    v := 'ok';
  EXCEPTION WHEN insufficient_privilege THEN v := SQLSTATE;
  END;
  UPDATE public.client_payments SET amount = 1 WHERE id = k || 'P11';
  GET DIAGNOSTICS i = ROW_COUNT;
  EXECUTE 'RESET ROLE';
  PERFORM pg_temp.eqt('anon call', v, '42501');
  PERFORM pg_temp.eqt('anon direct', i::text, '0');
  ok := ok || 'anon           : delete refused 42501; no EXECUTE on edit / delete; direct UPDATE 0 rows'::text;

  RAISE EXCEPTION 'ALL OK (rolled back):%', E'\n  ' || array_to_string(ok, E'\n  ');
END
$t$;
