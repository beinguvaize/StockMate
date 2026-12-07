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
  PERFORM set_config('request.jwt.claim.role', 'authenticated', true);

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
  RETURN jsonb_build_object('error', v_err, 'returns', rets, 'before', before, 'after', after);
END
$h$;

-- update_row(p_table, p_id, p_set): an UPDATE of one row by id, the way a
-- client edit reaches the table, so fixtures can drive UPDATE triggers.
CREATE OR REPLACE FUNCTION harness.update_row(p_table text, p_id text, p_set jsonb) RETURNS void
LANGUAGE plpgsql AS $u$
DECLARE sets text;
BEGIN
  SELECT string_agg(format('%I = (jsonb_populate_record(NULL::public.%I, $1)).%I', key, p_table, key), ', ')
    INTO sets FROM jsonb_object_keys(p_set) AS key;
  EXECUTE format('UPDATE public.%I SET %s WHERE id = $2', p_table, sets) USING p_set, p_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'harness.update_row: no % row %', p_table, p_id; END IF;
END
$u$;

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
