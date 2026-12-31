-- run_fixture(fx jsonb): load the given rows, make the call, report what is in
-- the tables afterwards. Lives only in the throwaway database. The caller wraps
-- each call in BEGIN ... ROLLBACK, so nothing survives a fixture.
CREATE SCHEMA IF NOT EXISTS harness;

CREATE OR REPLACE FUNCTION harness.run_fixture(fx jsonb) RETURNS jsonb
LANGUAGE plpgsql AS $h$
DECLARE
  t text; rows jsonb; args jsonb; k text; v jsonb;
  call_sql text := ''; arg_types jsonb; argtype text;
  before jsonb := '{}'::jsonb; after jsonb := '{}'::jsonb;
  v_err jsonb := null; v_ret jsonb := null; v_state text; v_msg text;
  tbls text[]; r jsonb; cols text; c jsonb; rets jsonb := '[]'::jsonb; fn text;
  v_role text; v_sub text; v_claims text;
BEGIN
  -- 1. given rows, triggers off (a restore-style load)
  SET LOCAL session_replication_role = replica;
  -- Only the columns a row names are inserted; the rest take the table default.
  FOR t, rows IN SELECT * FROM jsonb_each(fx->'given') LOOP
    FOR r IN SELECT * FROM jsonb_array_elements(rows) LOOP
      SELECT string_agg(quote_ident(key), ', ') INTO cols FROM jsonb_object_keys(r) AS key;
      EXECUTE format('INSERT INTO public.%I (%s) SELECT %s FROM jsonb_populate_record(NULL::public.%I, $1)',
                     t, cols, cols, t) USING r;
    END LOOP;
  END LOOP;
  SET LOCAL session_replication_role = origin;

  -- 2. who is calling
  PERFORM set_config('request.jwt.claim.sub', fx#>>'{given,users,0,id}', true);
  -- request headers as PostgREST sets them (environment.request_headers, a JSON object), else none
  PERFORM set_config('request.headers', COALESCE(fx#>>'{environment,request_headers}', ''), true);
  -- JWT claims as Supabase sets them (environment.jwt_claims); {{now_epoch}} becomes the clock now
  PERFORM set_config('request.jwt.claims', replace(COALESCE(fx#>>'{environment,jwt_claims}', ''), '"{{now_epoch}}"', extract(epoch from now())::bigint::text), true);
  v_sub := current_setting('request.jwt.claim.sub', true);
  v_claims := current_setting('request.jwt.claims', true);

  -- every table the expectations name, plus every given table
  SELECT array_agg(DISTINCT x) INTO tbls FROM (
    SELECT jsonb_object_keys(fx#>'{then,rows}') AS x
    UNION SELECT jsonb_object_keys(fx->'given')) s;
  FOREACH t IN ARRAY tbls LOOP
    EXECUTE format('SELECT COALESCE(jsonb_agg(to_jsonb(r)), ''[]'') FROM public.%I r', t) INTO rows;
    before := before || jsonb_build_object(t, rows);
  END LOOP;

  -- 3. the call(s), with named arguments cast to the declared parameter types.
  --    "when" is one call or a list run in order; the first error stops the list.
  FOR c IN SELECT * FROM jsonb_array_elements(CASE WHEN jsonb_typeof(fx->'when') = 'array'
                                                   THEN fx->'when' ELSE jsonb_build_array(fx->'when') END) LOOP
    EXIT WHEN v_err IS NOT NULL;
    call_sql := '';
    -- Each call is its own request: app.restoring (left on by restore_apply
    -- for the rest of its transaction) does not carry into the next call.
    PERFORM set_config('app.restoring', '', true);
    -- Who makes the call: "role" on the call, else environment.role, else the
    -- owner (postgres, as every fixture before roles existed). authenticated
    -- = a signed-in app (jwt sub = given users[0], or the call's "as_user");
    -- anon = signed out (no sub).
    v_role := COALESCE(c->>'role', fx#>>'{environment,role}');
    IF v_role IS NOT NULL AND v_role NOT IN ('authenticated', 'anon', 'service_role') THEN
      RAISE EXCEPTION 'harness: unknown role %', v_role;
    END IF;
    PERFORM set_config('request.jwt.claim.sub',
                       CASE WHEN v_role = 'anon' THEN '' ELSE COALESCE(c->>'as_user', v_sub, '') END, true);
    -- what auth.role() reads on branches that stub it (the request's role;
    -- 'authenticated' for owner-run fixtures, as those branches assume)
    PERFORM set_config('request.jwt.claim.role', COALESCE(v_role, 'authenticated'), true);
    PERFORM set_config('request.jwt.claims',
                       CASE WHEN v_role IS NULL OR fx#>>'{environment,jwt_claims}' IS NOT NULL THEN COALESCE(v_claims, '')
                            ELSE json_build_object('role', v_role,
                                   'sub', NULLIF(current_setting('request.jwt.claim.sub', true), ''))::text END, true);
    args := c->'args';
    -- "function" may name a schema (harness.update_row); the default is public.
    fn := CASE WHEN c->>'function' LIKE '%.%' THEN c->>'function' ELSE 'public.' || (c->>'function') END;
    FOR k, v IN SELECT * FROM jsonb_each(args) LOOP
      argtype := NULL;
      SELECT format_type(p.t, NULL) INTO argtype
        FROM pg_proc pr,
             LATERAL unnest(pr.proargnames, pr.proargtypes::oid[]) AS p(n, t)
       WHERE pr.proname = split_part(fn, '.', 2) AND pr.pronamespace = split_part(fn, '.', 1)::regnamespace
         AND p.n = k;
      IF argtype IS NULL THEN RAISE EXCEPTION 'harness: % has no parameter %', c->>'function', k; END IF;
      call_sql := call_sql || CASE WHEN call_sql = '' THEN '' ELSE ', ' END
        || format('%I => %s', k,
             CASE WHEN v = 'null'::jsonb THEN format('NULL::%s', argtype)
                  WHEN argtype IN ('jsonb', 'json') THEN format('%L::%s', v::text, argtype)
                  ELSE format('%L::%s', v #>> '{}', argtype) END);
    END LOOP;
    -- A fixture that expects no error runs the call with no surrounding
    -- subtransaction, exactly like a production RPC: one rule
    -- (tg_product_batches_log_movement) compares xmin with the top-level
    -- transaction id, which a savepoint would change. A fixture that expects
    -- an error needs the savepoint to catch it.
    IF v_role IS NOT NULL THEN EXECUTE format('SET LOCAL ROLE %I', v_role); END IF;
    IF fx#>'{then,error}' = 'null'::jsonb OR NOT (fx->'then' ? 'error') THEN
      EXECUTE format('SELECT to_jsonb(%I.%I(%s))', split_part(fn, '.', 1), split_part(fn, '.', 2), call_sql) INTO v_ret;
      SET CONSTRAINTS ALL IMMEDIATE;   -- run deferred checks (GL balance) inside the call
      SET CONSTRAINTS public.trg_gl_assert_balanced DEFERRED;
      SET CONSTRAINTS public.sale_items_sale_id_fkey, public.sales_return_items_return_id_fkey IMMEDIATE;
    ELSE
      BEGIN
        EXECUTE format('SELECT to_jsonb(%I.%I(%s))', split_part(fn, '.', 1), split_part(fn, '.', 2), call_sql) INTO v_ret;
        SET CONSTRAINTS ALL IMMEDIATE;
        SET CONSTRAINTS public.trg_gl_assert_balanced DEFERRED;
        SET CONSTRAINTS public.sale_items_sale_id_fkey, public.sales_return_items_return_id_fkey IMMEDIATE;
      EXCEPTION WHEN OTHERS THEN
        GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE, v_msg = MESSAGE_TEXT;
        v_err := jsonb_build_object('sqlstate', v_state, 'message', v_msg);
      END;
    END IF;
    RESET ROLE;
    -- a void function: no value
    IF (SELECT bool_and(pr.prorettype = 'void'::regtype) FROM pg_proc pr
         WHERE pr.proname = split_part(fn, '.', 2) AND pr.pronamespace = split_part(fn, '.', 1)::regnamespace) THEN
      v_ret := NULL;
    END IF;
    rets := rets || jsonb_build_array(v_ret);
  END LOOP;

  FOREACH t IN ARRAY tbls LOOP
    EXECUTE format('SELECT COALESCE(jsonb_agg(to_jsonb(r)), ''[]'') FROM public.%I r', t) INTO rows;
    after := after || jsonb_build_object(t, rows);
  END LOOP;
  PERFORM set_config('request.jwt.claim.sub', COALESCE(v_sub, ''), true);
  -- now: the transaction's clock, so a fixture can assert that a timestamp a
  -- rule set is "now" (run_fixtures.py: <column>_is_now) without knowing it.
  RETURN jsonb_build_object('error', v_err, 'returns', rets, 'before', before, 'after', after, 'now', to_jsonb(now()));
END
$h$;

-- update_row(p_table, p_id, p_set): an UPDATE of one row by id, the way a
-- client edit reaches the table, so fixtures can drive UPDATE triggers.
CREATE OR REPLACE FUNCTION harness.update_row(p_table text, p_id text, p_set jsonb) RETURNS void
LANGUAGE plpgsql AS $u$
DECLARE sets text; n bigint;
BEGIN
  SELECT string_agg(format('%I = (jsonb_populate_record(NULL::public.%I, $1)).%I', key, p_table, key), ', ')
    INTO sets FROM jsonb_object_keys(p_set) AS key;
  EXECUTE format('UPDATE public.%I SET %s WHERE id = $2', p_table, sets) USING p_set, p_id;
  -- EXECUTE does not set FOUND (it kept the value of the SELECT INTO above,
  -- so this check never fired before): read the row count.
  GET DIAGNOSTICS n = ROW_COUNT;
  IF n = 0 THEN RAISE EXCEPTION 'harness.update_row: no % row %', p_table, p_id; END IF;
END
$u$;

-- insert_row(p_table, p_row): a direct INSERT of one row, the way the web or
-- the phone writes a table without an RPC (columns the row names; the rest
-- take their defaults, tenant_id included). Run as the call's role, so RLS,
-- grants and every trigger apply exactly as for a client.
CREATE OR REPLACE FUNCTION harness.insert_row(p_table text, p_row jsonb) RETURNS void
LANGUAGE plpgsql AS $i$
DECLARE cols text;
BEGIN
  SELECT string_agg(quote_ident(key), ', ') INTO cols FROM jsonb_object_keys(p_row) AS key;
  EXECUTE format('INSERT INTO public.%I (%s) SELECT %s FROM jsonb_populate_record(NULL::public.%I, $1)',
                 p_table, cols, cols, p_table) USING p_row;
END
$i$;

-- delete_row(p_table, p_id): a direct DELETE of one row by id. A row the
-- caller cannot see (RLS) is an error here, so a refused delete is not
-- mistaken for a done one.
CREATE OR REPLACE FUNCTION harness.delete_row(p_table text, p_id text) RETURNS void
LANGUAGE plpgsql AS $d$
DECLARE n bigint;
BEGIN
  EXECUTE format('DELETE FROM public.%I WHERE id::text = $1', p_table) USING p_id;
  GET DIAGNOSTICS n = ROW_COUNT;
  IF n = 0 THEN RAISE EXCEPTION 'harness.delete_row: no % row % visible to %', p_table, p_id, current_user; END IF;
END
$d$;

-- Restores, driven through the owner-facing functions (restore_begin,
-- export_shop_table, restore_stage, restore_apply, restore_undo; loaded from
-- 20261022_restore_a_shop_exactly.sql by run.sh) as the call's role.
-- _restore_job: the newest job of a shop in a state, read as the owner of the
-- table (restore_jobs is closed to clients), so the calls below can pass its
-- id the way the app does.
CREATE OR REPLACE FUNCTION harness._restore_job(p_tenant uuid, p_status text, p_source text) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $j$
BEGIN
  RETURN (SELECT id FROM public.restore_jobs
           WHERE tenant_id = p_tenant AND status = p_status AND source = p_source
           ORDER BY created_at DESC, applied_at DESC NULLS LAST LIMIT 1);
END
$j$;

-- stage_backup(p_tenant, p_strip): take a backup of the shop as it stands
-- (every table export_shop_table pages out) and stage it into a new restore
-- job, as BackupRestore does. p_strip {"table": ["column", ...]} removes keys
-- from every staged row: a file written before those columns existed.
CREATE OR REPLACE FUNCTION harness.stage_backup(p_tenant uuid, p_strip jsonb DEFAULT '{}'::jsonb) RETURNS void
LANGUAGE plpgsql AS $b$
DECLARE
  v_job uuid; r record; v_page jsonb; v_off int; v_chunk int; k text;
BEGIN
  v_job := public.restore_begin(p_tenant, '{"source":"harness"}'::jsonb);
  FOR r IN SELECT * FROM public.shop_backup_tables() LOOP
    v_off := 0; v_chunk := 0;
    LOOP
      v_page := public.export_shop_table(p_tenant, r.table_name, v_off, 1000);
      FOR k IN SELECT jsonb_array_elements_text(COALESCE(p_strip -> r.table_name, '[]'::jsonb)) LOOP
        SELECT COALESCE(jsonb_agg(e - k), '[]'::jsonb) INTO v_page FROM jsonb_array_elements(v_page) e;
      END LOOP;
      PERFORM public.restore_stage(v_job, r.table_name, v_chunk, v_page);
      EXIT WHEN jsonb_array_length(v_page) < 1000;
      v_off := v_off + 1000; v_chunk := v_chunk + 1;
    END LOOP;
  END LOOP;
END
$b$;

CREATE OR REPLACE FUNCTION harness.apply_restore(p_tenant uuid) RETURNS void
LANGUAGE plpgsql AS $a$
DECLARE v_job uuid := harness._restore_job(p_tenant, 'STAGING', 'FILE');
BEGIN
  IF v_job IS NULL THEN RAISE EXCEPTION 'harness.apply_restore: nothing staged'; END IF;
  PERFORM public.restore_apply(v_job);
END
$a$;

CREATE OR REPLACE FUNCTION harness.undo_restore(p_tenant uuid) RETURNS void
LANGUAGE plpgsql AS $u$
DECLARE v_job uuid := harness._restore_job(p_tenant, 'APPLIED', 'FILE');
BEGIN
  IF v_job IS NULL THEN RAISE EXCEPTION 'harness.undo_restore: no applied restore'; END IF;
  PERFORM public.restore_undo(v_job);
END
$u$;

-- strip_snapshot(p_tenant, p_strip): remove keys from the Undo snapshot of the
-- shop's newest applied restore, as if that snapshot had been written before
-- those columns existed (a restore applied before a migration, undone after).
-- restore_snapshots is closed to clients, so this runs as its owner.
CREATE OR REPLACE FUNCTION harness.strip_snapshot(p_tenant uuid, p_strip jsonb) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $s$
DECLARE v_job uuid := harness._restore_job(p_tenant, 'APPLIED', 'FILE'); t text; cols jsonb; k text;
BEGIN
  IF v_job IS NULL THEN RAISE EXCEPTION 'harness.strip_snapshot: no applied restore'; END IF;
  FOR t, cols IN SELECT * FROM jsonb_each(p_strip) LOOP
    FOR k IN SELECT jsonb_array_elements_text(cols) LOOP
      UPDATE public.restore_snapshots sn
         SET rows = (SELECT COALESCE(jsonb_agg(e - k), '[]'::jsonb) FROM jsonb_array_elements(sn.rows) e)
       WHERE sn.job_id = v_job AND sn.table_name = t;
    END LOOP;
  END LOOP;
END
$s$;

-- Production's snapshot schema (20260722_snapshot_convention), for migrations
-- that save rows or bodies before changing them (20270167).
CREATE SCHEMA IF NOT EXISTS snap;
CREATE TABLE IF NOT EXISTS snap.registry (
  table_name  text PRIMARY KEY,
  reason      text NOT NULL,
  row_count   bigint,
  created_at  timestamptz NOT NULL DEFAULT now(),
  created_by  text NOT NULL DEFAULT current_user,
  expires_at  timestamptz
);
