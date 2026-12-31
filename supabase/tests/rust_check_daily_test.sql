-- ==============================================================
-- Rust check counts (20270252). One DO block ending in RAISE EXCEPTION, so
-- nothing persists. Before it is applied, run on DEV with the migration in
-- front in the same file (one transaction).
-- ==============================================================
CREATE OR REPLACE FUNCTION pg_temp.eqt(p_label text, p_got text, p_want text) RETURNS void LANGUAGE plpgsql AS
$$ BEGIN IF p_got IS DISTINCT FROM p_want THEN RAISE EXCEPTION 'FAIL %: got [%] want [%]', p_label, p_got, p_want; END IF; END $$;
CREATE OR REPLACE FUNCTION pg_temp.as_user(p uuid) RETURNS void LANGUAGE sql AS $$
  SELECT set_config('request.jwt.claims', json_build_object('sub', p, 'role', 'authenticated')::text, true),
         set_config('request.jwt.claim.sub', p::text, true) $$;
CREATE OR REPLACE FUNCTION pg_temp.try(p_sql text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE v text; BEGIN EXECUTE p_sql INTO v; RETURN v; EXCEPTION WHEN OTHERS THEN RETURN SQLSTATE; END $$;

DO $t$
DECLARE
  tag text := substr(md5(gen_random_uuid()::text), 1, 6);
  ta uuid := gen_random_uuid(); tb uuid := gen_random_uuid();
  ua uuid := gen_random_uuid(); ub uuid := gen_random_uuid(); adm uuid := gen_random_uuid();
  k1 uuid := gen_random_uuid(); k2 uuid := gen_random_uuid();
  d date := current_date;
  q text := 'SELECT public.record_rust_check(%L, %L, %L, %L, %s, %s, %s, %s, %s)';
  row_ text := 'SELECT string_agg(concat_ws(''/'', same, known_diff, unknown_diff, skipped, failed), '' '' ORDER BY same) FROM public.rust_check_daily WHERE tenant_id = %L';
BEGIN
  INSERT INTO public.tenants (id, name, slug) VALUES (ta, 'Rust check A ' || tag, 'rc-a-' || tag), (tb, 'Rust check B ' || tag, 'rc-b-' || tag);
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES
    (ua::text, 'rc a', ta, ARRAY['STAFF']), (ub::text, 'rc b', tb, ARRAY['OWNER']);
  PERFORM set_config('app.restoring', 'on', true);
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (adm::text, 'rc admin', tb, ARRAY['GLOBAL_ADMIN']);
  PERFORM set_config('app.restoring', '', true);

  PERFORM pg_temp.as_user(ua);
  -- 1. kept; the same totals again (a lost answer) change nothing
  PERFORM pg_temp.eqt('1', pg_temp.try(format(q, ta, d, k1, false, 10, 1, 0, 2, 0)), 'true');
  PERFORM pg_temp.eqt('1 again', pg_temp.try(format(q, ta, d, k1, false, 10, 1, 0, 2, 0)), 'true');
  PERFORM pg_temp.eqt('1 row', pg_temp.try(format(row_, ta)), '10/1/0/2/0');
  -- 2. larger totals replace, smaller (an older message arriving late) do not
  PERFORM pg_temp.try(format(q, ta, d, k1, false, 15, 1, 1, 2, 0));
  PERFORM pg_temp.try(format(q, ta, d, k1, false, 12, 1, 0, 2, 0));
  PERFORM pg_temp.eqt('2', pg_temp.try(format(row_, ta)), '15/1/1/2/0');
  -- 3. another browser, and edited bills, have their own rows
  PERFORM pg_temp.try(format(q, ta, d, k2, false, 20, 0, 0, 0, 0));
  PERFORM pg_temp.try(format(q, ta, d, k1, true, 3, 1, 0, 0, 0));
  PERFORM pg_temp.eqt('3', pg_temp.try(format(row_, ta)), '3/1/0/0/0 15/1/1/2/0 20/0/0/0/0');
  -- 4. another shop's id, a day out of range, a missing key: not taken
  PERFORM pg_temp.eqt('4 shop', pg_temp.try(format(q, tb, d, k1, false, 1, 0, 0, 0, 0)), 'false');
  PERFORM pg_temp.eqt('4 old', pg_temp.try(format(q, ta, d - 32, k1, false, 1, 0, 0, 0, 0)), 'false');
  PERFORM pg_temp.eqt('4 future', pg_temp.try(format(q, ta, d + 2, k1, false, 1, 0, 0, 0, 0)), 'false');
  PERFORM pg_temp.eqt('4 key', pg_temp.try(format(q, ta, d, NULL, false, 1, 0, 0, 0, 0)), 'false');
  PERFORM pg_temp.eqt('4 b empty', COALESCE(pg_temp.try(format(row_, tb)), 'none'), 'none');
  -- 5. silly numbers are held in range
  PERFORM pg_temp.try(format(q, ta, d - 1, k1, false, -5, 2147483647, 0, 0, 0));
  PERFORM pg_temp.eqt('5', (SELECT concat_ws('/', same, known_diff) FROM public.rust_check_daily WHERE tenant_id = ta AND day = d - 1), '0/1000000');
  -- 6. at most 200 keys a day; a known key still updates
  INSERT INTO public.rust_check_daily (tenant_id, day, day_key, edited) SELECT ta, d - 2, gen_random_uuid(), false FROM generate_series(1, 199);
  PERFORM pg_temp.eqt('6 last', pg_temp.try(format(q, ta, d - 2, k1, false, 1, 0, 0, 0, 0)), 'true');
  PERFORM pg_temp.eqt('6 full', pg_temp.try(format(q, ta, d - 2, k2, false, 1, 0, 0, 0, 0)), 'false');
  PERFORM pg_temp.eqt('6 known', pg_temp.try(format(q, ta, d - 2, k1, false, 2, 0, 0, 0, 0)), 'true');
  DELETE FROM public.rust_check_daily WHERE tenant_id = ta AND day < d;

  -- 7. who sees what, as the real role
  SET LOCAL ROLE authenticated;
  PERFORM pg_temp.eqt('7 own shop reads nothing', (SELECT count(*) FROM public.rust_check_daily)::text, '0');
  PERFORM pg_temp.eqt('7 no direct write', pg_temp.try(format('INSERT INTO public.rust_check_daily (tenant_id, day, day_key, edited) VALUES (%L, %L, %L, false) RETURNING 1', ta, d, k1)), '42501');
  PERFORM pg_temp.eqt('7 no update', pg_temp.try('UPDATE public.rust_check_daily SET same = 1 RETURNING 1'), '42501');
  PERFORM pg_temp.eqt('7 no delete', pg_temp.try('DELETE FROM public.rust_check_daily RETURNING 1'), '42501');
  PERFORM pg_temp.eqt('7 summary empty', (SELECT count(*) FROM public.rust_check_summary(30))::text, '0');
  PERFORM pg_temp.eqt('7 may send', pg_temp.try(format(q, ta, d, k1, false, 15, 1, 1, 2, 0)), 'true');
  RESET ROLE;
  PERFORM pg_temp.as_user(ub);
  SET LOCAL ROLE authenticated;
  PERFORM pg_temp.eqt('7 other owner', (SELECT count(*) FROM public.rust_check_summary(30))::text, '0');
  RESET ROLE;
  PERFORM pg_temp.as_user(adm);
  SET LOCAL ROLE authenticated;
  PERFORM pg_temp.eqt('7 admin', (SELECT concat_ws('/', days, same, known_diff, unknown_diff, skipped, failed, edited_same, edited_diff)
    FROM public.rust_check_summary(30) WHERE tenant_id = ta), '1/38/2/1/2/0/3/1');
  RESET ROLE;
  PERFORM set_config('request.jwt.claims', '', true), set_config('request.jwt.claim.sub', '', true);
  PERFORM pg_temp.eqt('7 signed out', pg_temp.try(format(q, ta, d, k1, false, 1, 0, 0, 0, 0)), '42501');
  PERFORM pg_temp.eqt('7 anon', has_function_privilege('anon', 'public.record_rust_check(uuid,date,uuid,boolean,integer,integer,integer,integer,integer)', 'EXECUTE')::text, 'false');

  -- 8. no text column, not in a backup, the rest of the list kept
  PERFORM pg_temp.eqt('8 types', (SELECT string_agg(DISTINCT data_type, ',' ORDER BY data_type) FROM information_schema.columns
    WHERE table_schema = 'public' AND table_name = 'rust_check_daily'), 'boolean,date,integer,uuid');
  PERFORM pg_temp.eqt('8 backup', EXISTS (SELECT 1 FROM public.shop_backup_tables() WHERE table_name = 'rust_check_daily')::text, 'false');
  PERFORM pg_temp.eqt('8 list', (SELECT bool_and(x = ANY (public.shop_backup_excluded()))
    FROM unnest(ARRAY['users', 'processed_ops', 'plan_limit_overages', 'rust_check_daily']) x)::text, 'true');
  RAISE EXCEPTION 'ALL OK (rolled back): 1-8';
END
$t$;
