-- ==============================================================
-- Restore: every shop table, each with rows, comes back as it was
-- ==============================================================
-- restore_test.sql reads the text of each trigger for the guard, and its round
-- trip is only as good as the rows its shop has: a trigger that names the guard
-- and acts all the same goes unseen on a table with no rows. This test does not
-- read a word of any trigger. It makes a shop with rows in EVERY table of
-- shop_backup_tables(), lets the triggers run, and compares what comes back.
--
--   1. FILL       a throwaway shop; at least one row in every shop table, all of
--                 its columns filled where they can be, a second one with as
--                 little as the table takes, and one more for each value a
--                 CHECK lists. Triggers are off while the rows go in, so
--                 nothing derived (ledger, journal, stock) is there yet: a trigger
--                 that acts during the restore has something to add.
--                 A table nobody can make a row for fails the test: add its
--                 values to pg_temp.give.
--   2. OVER       back up, restore over the same shop (its DELETE triggers run
--                 too): every table as before, also e_invoice_irn, which a
--                 restore keeps.
--   3. EMPTY      the shop wiped, then restored from the same backup: every
--                 restored table as before, none missing, none written twice.
--   4. UNDO       that restore undone: every restored table empty again, but for
--                 invoice_counters: a number a customer may hold is never issued
--                 again, so a restore and its undo keep the highest.
--                 In 2 to 4 the tables with a tenant_id that a backup leaves out
--                 (logins, audit log, ...) must not change either.
--   5. PROOF      steps 2 to 4 again with a faulty trigger, once for each fault
--                 below. Each one names the guard and ignores it; each must fail.
--
-- Leaves NOTHING behind: one transaction, always rolled back. It takes a lock on
-- the shop tables while it runs (triggers off and on): DEV or a local copy only,
-- never production. No shop is needed and none is touched.
--
-- Local: supabase/tests/restore_every_table_local.sh. Over MCP on DEV: run the
-- file with a RAISE in place of the closing SELECT and ROLLBACK.

BEGIN;
SET LOCAL client_min_messages = warning;

CREATE TEMP TABLE _results (n serial, check_name text, outcome text) ON COMMIT DROP;
CREATE TEMP TABLE _fp (tag text, tbl text, kind text, rows bigint, md5 text) ON COMMIT DROP;
CREATE TEMP TABLE _off (tbl text, trg text, how "char") ON COMMIT DROP;

-- Values that a table's rules ask for, or that wake its triggers, and that cannot be read off its
-- columns. {sales} = the id of this shop's full row in sales. A column the database lacks is left out.
CREATE FUNCTION pg_temp.give(p_table text, p_t uuid) RETURNS jsonb LANGUAGE sql AS $f$
  SELECT COALESCE((
    SELECT jsonb_object_agg(k, v)
      FROM jsonb_each(regexp_replace($j${
        "accounts":             {"type": "CASH"},
        "account_transactions": {"direction": "IN", "ref_type": "SALE", "ref_id": "RT-another-sale"},
        "business_profile":     {"auto_irn_enabled": true},
        "inventory_balances":   {"product_id": "{products}"},
        "invoices":             {"id": "INV-{sales}", "sale_id": "{sales}", "invoice_number": "INV-0001", "irn": null, "irn_status": "PENDING"},
        "movement_log":         {"product_id": "{products}"},
        "products":             {"product_type": "SERVICE", "stock": 7, "tax_rate": 5, "taxRate": 18},
        "sale_items":           {"product_id": "{products}"},
        "sales":                {"shopId": "{clients}", "paidAmount": 5, "totalAmount": 9}
      }$j$, '\{(\w+)\}', 'RT-\1-' || left(p_t::text, 8), 'g')::jsonb -> p_table) AS e(k, v)
     WHERE k IN (SELECT attname FROM pg_attribute WHERE attrelid = ('public.' || quote_ident(p_table))::regclass AND attnum > 0 AND NOT attisdropped)
  ), '{}'::jsonb)
$f$;

-- The values a CHECK lists for this column, or none.
CREATE FUNCTION pg_temp.listed(p_table text, p_col text) RETURNS text[] LANGUAGE sql AS $f$
  SELECT COALESCE(array_agg(DISTINCT m[1]), '{}')
    FROM pg_constraint c
    JOIN pg_attribute a ON a.attrelid = c.conrelid AND a.attnum = c.conkey[1]
    CROSS JOIN LATERAL regexp_matches(pg_get_constraintdef(c.oid), '''([^'']*)''::', 'g') m
   WHERE c.conrelid = ('public.' || quote_ident(p_table))::regclass AND c.contype = 'c'
     AND cardinality(c.conkey) = 1 AND a.attname = p_col
     AND pg_get_constraintdef(c.oid) ~ '= ANY|= ''' AND m[1] <> ''
$f$;

-- One row for a table, as JSON. p_full: every column that can be filled; else only what the table insists on.
CREATE FUNCTION pg_temp.make_row(p_table text, p_t uuid, p_full boolean) RETURNS jsonb LANGUAGE plpgsql AS $f$
DECLARE
  c     record;
  fk    record;
  v     text;
  v_row jsonb := '{}';
BEGIN
  FOR c IN
    SELECT a.attname AS col, a.attnum, a.attnotnull AS must, a.atthasdef AS has_default,
           format_type(a.atttypid, NULL) AS typ, ty.typcategory AS cat, a.atttypid AS oid, ty.typtype
      FROM pg_attribute a JOIN pg_type ty ON ty.oid = a.atttypid
     WHERE a.attrelid = ('public.' || quote_ident(p_table))::regclass AND a.attnum > 0 AND NOT a.attisdropped
       AND a.attgenerated::text = '' AND a.attidentity::text = ''
     ORDER BY a.attnum
  LOOP
    IF c.col = 'tenant_id' THEN v_row := v_row || jsonb_build_object(c.col, p_t); CONTINUE; END IF;
    CONTINUE WHEN NOT p_full AND (NOT c.must OR c.has_default) AND c.col <> 'id';
    -- a live row: not deleted, voided, cancelled or taken back
    CONTINUE WHEN NOT c.must AND c.col ~* '(delete|void|cancel|revers|revok|archiv|undone|replaced)';

    v := NULL;
    -- its parent in this shop (the tables are filled parents first)
    SELECT con.confrelid::regclass::text AS parent, pa.attname AS pcol,
           EXISTS (SELECT 1 FROM pg_attribute x WHERE x.attrelid = con.confrelid AND x.attname = 'tenant_id' AND NOT x.attisdropped) AS in_shop,
           con.confrelid = con.conrelid AS self
      INTO fk
      FROM pg_constraint con
      CROSS JOIN LATERAL unnest(con.conkey, con.confkey) AS k(ck, pk)
      JOIN pg_attribute pa ON pa.attrelid = con.confrelid AND pa.attnum = k.pk
     WHERE con.conrelid = ('public.' || quote_ident(p_table))::regclass AND con.contype = 'f' AND k.ck = c.attnum
     LIMIT 1;
    IF FOUND THEN
      CONTINUE WHEN fk.self;
      IF fk.in_shop THEN
        EXECUTE format('SELECT %I::text FROM %s WHERE tenant_id::text = $1 ORDER BY 1 LIMIT 1', fk.pcol, fk.parent) INTO v USING p_t::text;
      ELSE
        EXECUTE format('SELECT %I::text FROM %s ORDER BY (%I::text = $1) DESC LIMIT 1', fk.pcol, fk.parent, fk.pcol) INTO v USING p_t::text;
      END IF;
      CONTINUE WHEN v IS NULL;
      v_row := v_row || jsonb_build_object(c.col, v); CONTINUE;
    END IF;

    v := (pg_temp.listed(p_table, c.col))[1];
    IF v IS NULL AND c.col ~ '(_id|Id)$' AND to_regclass('public.' || quote_ident(regexp_replace(c.col, '(_id|Id)$', '') || 's')) IS NOT NULL THEN
      BEGIN   -- names its parent without a foreign key
        EXECUTE format('SELECT id::text FROM public.%I WHERE tenant_id::text = $1 ORDER BY 1 LIMIT 1', regexp_replace(c.col, '(_id|Id)$', '') || 's')
          INTO v USING p_t::text;
      EXCEPTION WHEN undefined_column THEN v := NULL;
      END;
    END IF;
    IF v IS NULL THEN
      v := CASE
        WHEN c.typtype = 'e' THEN (SELECT enumlabel FROM pg_enum WHERE enumtypid = c.oid ORDER BY enumsortorder LIMIT 1)
        WHEN c.typ = 'uuid' THEN md5(p_t::text || p_table || c.col)::uuid::text
        WHEN c.cat = 'N' THEN '1'
        WHEN c.cat = 'B' AND NOT c.has_default THEN 'false'
        WHEN c.cat = 'D' AND NOT c.has_default THEN CASE WHEN c.typ LIKE 'time %' THEN '10:00' ELSE now()::text END
        WHEN c.cat = 'S' AND c.col = 'id' THEN 'RT-' || p_table || '-' || left(p_t::text, 8)
        WHEN c.cat = 'S' AND c.col ~* 'date$|_at$|_on$' THEN to_char(current_date, 'YYYY-MM-DD')
        WHEN c.cat = 'S' AND c.col ~* 'payment_(type|method|mode)$|paymentMethod' THEN 'CASH'
        WHEN c.cat = 'S' AND NOT c.has_default THEN 'RT ' || c.col
      END;
    END IF;
    IF v IS NULL AND c.must AND NOT c.has_default THEN
      v_row := v_row || jsonb_build_object(c.col, CASE WHEN c.typ LIKE '%[]' THEN '[]'::jsonb ELSE '{}'::jsonb END);
    ELSIF v IS NOT NULL THEN
      v_row := v_row || jsonb_build_object(c.col, v);
    END IF;
  END LOOP;
  RETURN v_row || CASE WHEN p_full THEN pg_temp.give(p_table, p_t) ELSE '{}'::jsonb END;
END $f$;

CREATE FUNCTION pg_temp.put_row(p_table text, p_row jsonb) RETURNS void LANGUAGE plpgsql AS $f$
DECLARE v_cols text;
BEGIN
  SELECT string_agg(quote_ident(k), ', ') INTO v_cols FROM jsonb_object_keys(p_row) k;
  EXECUTE format('INSERT INTO public.%I (%s) SELECT %s FROM jsonb_populate_record(NULL::public.%I, $1)', p_table, v_cols, v_cols, p_table) USING p_row;
END $f$;

CREATE FUNCTION pg_temp.other_id(p_row jsonb, p_mark text) RETURNS jsonb LANGUAGE sql AS $f$
  SELECT CASE WHEN p_row ->> 'id' IS NULL THEN '{}'::jsonb
              WHEN p_row ->> 'id' ~ '^[0-9a-f]{8}-[0-9a-f]{4}-' THEN jsonb_build_object('id', md5((p_row ->> 'id') || p_mark)::uuid)
              ELSE jsonb_build_object('id', (p_row ->> 'id') || '-' || p_mark) END
$f$;

CREATE FUNCTION pg_temp.fill(p_t uuid) RETURNS text LANGUAGE plpgsql AS $f$
DECLARE
  r record; c record; v text; v_row jsonb; v_first text; v_bare int := 0;
  v_more int := 0; v_least text[] := '{}'; v_bad text[] := '{}'; v_n int := 0;
BEGIN
  INSERT INTO _off
  SELECT cl.relname, t.tgname, t.tgenabled FROM pg_trigger t JOIN pg_class cl ON cl.oid = t.tgrelid
   WHERE NOT t.tgisinternal AND t.tgenabled <> 'D' AND cl.relnamespace = 'public'::regnamespace
     AND cl.relname IN (SELECT table_name FROM public.shop_backup_tables());
  FOR r IN SELECT * FROM _off LOOP EXECUTE format('ALTER TABLE public.%I DISABLE TRIGGER %I', r.tbl, r.trg); END LOOP;

  FOR r IN SELECT table_name AS tbl FROM public.shop_backup_tables() ORDER BY ord, table_name LOOP
    v_first := NULL;
    v_row := pg_temp.make_row(r.tbl, p_t, true);
    BEGIN
      PERFORM pg_temp.put_row(r.tbl, v_row);
    EXCEPTION WHEN OTHERS THEN
      v_first := SQLERRM;
      BEGIN
        v_row := pg_temp.make_row(r.tbl, p_t, false);
        PERFORM pg_temp.put_row(r.tbl, v_row);
        v_least := v_least || format('%s (%s)', r.tbl, v_first);
      EXCEPTION WHEN OTHERS THEN
        v_bad := v_bad || format('%s (%s)', r.tbl, SQLERRM);
        CONTINUE;
      END;
    END;
    v_n := v_n + 1;
    -- a second one with only what the table insists on: triggers that fill in a blank have one to fill
    BEGIN
      IF v_first IS NULL THEN
        PERFORM pg_temp.put_row(r.tbl, pg_temp.make_row(r.tbl, p_t, false) || pg_temp.other_id(v_row, 'z'));
        v_bare := v_bare + 1;
      END IF;
    EXCEPTION WHEN OTHERS THEN NULL;   -- one row for each shop, or a rule between its columns
    END;
    -- one more for each other value a CHECK lists; one that another rule refuses is left out
    FOR c IN SELECT k AS col FROM jsonb_object_keys(v_row) k WHERE cardinality(pg_temp.listed(r.tbl, k)) > 1 LOOP
      FOREACH v IN ARRAY pg_temp.listed(r.tbl, c.col) LOOP
        CONTINUE WHEN v = v_row ->> c.col OR NOT v_row ? 'id';
        BEGIN
          PERFORM pg_temp.put_row(r.tbl, v_row || jsonb_build_object(c.col, v) || pg_temp.other_id(v_row, c.col || '-' || v));
          v_more := v_more + 1;
        EXCEPTION WHEN OTHERS THEN NULL;
        END;
      END LOOP;
    END LOOP;
  END LOOP;

  SET CONSTRAINTS ALL IMMEDIATE;   -- nothing pending when the triggers come back on
  FOR r IN SELECT * FROM _off LOOP
    EXECUTE format('ALTER TABLE public.%I ENABLE %s TRIGGER %I', r.tbl,
                   CASE r.how WHEN 'A' THEN 'ALWAYS' WHEN 'R' THEN 'REPLICA' ELSE '' END, r.trg);
  END LOOP;
  IF cardinality(v_bad) > 0 THEN
    RAISE EXCEPTION 'no row could be made for: %. Add the values they ask for to pg_temp.give', array_to_string(v_bad, '; ');
  END IF;
  RETURN format('%s tables, each with a row; %s of them also with a bare one, %s more rows for listed values; no full row in: %s',
                v_n, v_bare, v_more, COALESCE(NULLIF(array_to_string(v_least, '; '), ''), 'none'));
END $f$;

-- kind: RESTORE and PRESERVE as shop_backup_tables() says; OTHER = has a tenant_id, not in a backup
-- (the tables with a leading _ too: deletions for the phones to fetch, for one).
CREATE FUNCTION pg_temp.take(p_tag text, p_t uuid) RETURNS void LANGUAGE plpgsql AS $f$
DECLARE r record;
BEGIN
  DELETE FROM _fp WHERE tag = p_tag;
  FOR r IN
    SELECT table_name AS tbl, mode AS kind FROM public.shop_backup_tables()
    UNION ALL
    SELECT cl.relname, 'OTHER' FROM pg_class cl JOIN pg_attribute a ON a.attrelid = cl.oid AND a.attname = 'tenant_id' AND NOT a.attisdropped
     WHERE cl.relkind = 'r' AND cl.relnamespace = 'public'::regnamespace AND cl.relname NOT LIKE 'restore\_%'
       AND cl.relname NOT IN (SELECT table_name FROM public.shop_backup_tables())
  LOOP
    EXECUTE format('INSERT INTO _fp SELECT $1, $2, $3, count(*), md5(COALESCE(string_agg(to_jsonb(x)::text, ''|'' ORDER BY to_jsonb(x)::text), ''''))
                      FROM public.%I x WHERE tenant_id::text = $4', r.tbl) USING p_tag, r.tbl, r.kind, p_t::text;
  END LOOP;
END $f$;

-- Tables that differ between two fingerprints, with their row counts; NULL when none does.
CREATE FUNCTION pg_temp.differ(p_a text, p_b text, p_kinds text[]) RETURNS text LANGUAGE sql AS $f$
  SELECT string_agg(format('%s (%s rows, was %s)', a.tbl, b.rows, a.rows), ', ' ORDER BY a.tbl)
    FROM _fp a JOIN _fp b USING (tbl) WHERE a.tag = p_a AND b.tag = p_b AND a.kind = ANY (p_kinds) AND a.md5 <> b.md5
$f$;

CREATE FUNCTION pg_temp.back_up(p_t uuid) RETURNS uuid LANGUAGE plpgsql AS $f$
DECLARE v_job uuid; r record; v_page jsonb; v_off int; v_chunk int;
BEGIN
  v_job := public.restore_begin(p_t, '{"source":"restore_every_table_test"}');
  FOR r IN SELECT table_name FROM public.shop_backup_tables() LOOP
    v_off := 0; v_chunk := 0;
    LOOP
      v_page := public.export_shop_table(p_t, r.table_name, v_off, 1000);
      PERFORM public.restore_stage(v_job, r.table_name, v_chunk, v_page);
      EXIT WHEN jsonb_array_length(v_page) < 1000;
      v_off := v_off + 1000; v_chunk := v_chunk + 1;
    END LOOP;
  END LOOP;
  RETURN v_job;
END $f$;

-- Steps 2 to 4, all undone again. NULL when the shop came back as it was each time; else what did not.
CREATE FUNCTION pg_temp.round_trip(p_t uuid, p_fault text DEFAULT NULL) RETURNS text LANGUAGE plpgsql AS $f$
DECLARE v_over uuid; v_empty uuid; r record; v_bad text; v_msg text;
BEGIN
  BEGIN
    IF p_fault IS NOT NULL THEN EXECUTE p_fault; END IF;
    PERFORM pg_temp.take('A', p_t);
    v_over := pg_temp.back_up(p_t);
    PERFORM public.restore_apply(v_over);
    PERFORM pg_temp.take('B', p_t);
    v_bad := pg_temp.differ('A', 'B', ARRAY['RESTORE', 'PRESERVE', 'OTHER']);
    IF v_bad IS NOT NULL THEN RAISE EXCEPTION 'restored over the shop, not as it was: %', v_bad; END IF;

    v_empty := pg_temp.back_up(p_t);
    -- app.restoring is on until the transaction ends (restore_apply set it): the wipe is a restore's own
    FOR r IN SELECT table_name FROM public.shop_backup_tables() ORDER BY ord DESC, table_name DESC LOOP
      EXECUTE format('DELETE FROM public.%I WHERE tenant_id::text = $1', r.table_name) USING p_t::text;
    END LOOP;
    PERFORM pg_temp.take('E', p_t);
    SELECT string_agg(tbl, ', ') INTO v_bad FROM _fp WHERE tag = 'E' AND kind <> 'OTHER' AND rows > 0;
    IF v_bad IS NOT NULL THEN RAISE EXCEPTION 'the shop could not be emptied: %', v_bad; END IF;
    PERFORM public.restore_apply(v_empty);
    PERFORM pg_temp.take('C', p_t);
    v_bad := pg_temp.differ('A', 'C', ARRAY['RESTORE', 'OTHER']);
    IF v_bad IS NOT NULL THEN RAISE EXCEPTION 'restored into the empty shop, not as it was: %', v_bad; END IF;

    PERFORM public.restore_undo(v_empty);
    PERFORM pg_temp.take('D', p_t);
    DELETE FROM _fp WHERE tag = 'D' AND tbl = 'invoice_counters';   -- kept on purpose
    v_bad := pg_temp.differ('E', 'D', ARRAY['RESTORE', 'OTHER']);
    IF v_bad IS NOT NULL THEN RAISE EXCEPTION 'undone, not as before: %', v_bad; END IF;
    RAISE EXCEPTION 'round_trip:ok';
  EXCEPTION WHEN OTHERS THEN
    v_msg := NULLIF(SQLERRM, 'round_trip:ok');
  END;
  RETURN v_msg;
END $f$;

DO $test$
DECLARE
  t       uuid := gen_random_uuid();
  u       uuid := gen_random_uuid();
  v_msg   text;
  v_ok    int := 0;
  f       record;
  v_began timestamptz := clock_timestamp();
BEGIN
  PERFORM pg_temp.put_row('tenants', jsonb_build_object('id', t, 'name', 'Restore every table test')
    || CASE WHEN EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'tenants' AND column_name = 'slug')
            THEN jsonb_build_object('slug', 'rt-' || t) ELSE '{}'::jsonb END);   -- the local copy has no slug
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (u::text, 'rt owner', t, ARRAY['OWNER']);
  -- auth.uid() reads the first on Supabase, the local copy the second
  PERFORM set_config('request.jwt.claims', json_build_object('sub', u, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', u::text, true);
  PERFORM set_config('rt.shop', t::text, true);

  INSERT INTO _results (check_name, outcome) VALUES ('fill', 'OK: ' || pg_temp.fill(t));
  PERFORM pg_temp.take('F', t);
  SELECT string_agg(tbl, ', ') INTO v_msg FROM _fp WHERE tag = 'F' AND kind <> 'OTHER' AND rows = 0;
  IF v_msg IS NOT NULL THEN RAISE EXCEPTION 'restore_every_table: no row in %', v_msg; END IF;

  v_msg := pg_temp.round_trip(t);
  IF v_msg IS NOT NULL THEN RAISE EXCEPTION 'restore_every_table: %', v_msg; END IF;
  INSERT INTO _results (check_name, outcome)
  SELECT 'round trip', format('OK: over the shop, into the empty shop, undone: %s tables, %s rows; %s other tables untouched',
         count(*) FILTER (WHERE kind <> 'OTHER'), sum(rows) FILTER (WHERE kind <> 'OTHER'), count(*) FILTER (WHERE kind = 'OTHER')) FROM _fp WHERE tag = 'F';

  -- ── 5. the faults: triggers of this test alone, gone with its rollback ──────
  FOR f IN SELECT * FROM (VALUES
    ('a cash book row written twice', 'account_transactions', 'AFTER INSERT ON public.account_transactions FOR EACH ROW',
      $b$ IF public.is_restoring() THEN NULL; END IF;
          IF pg_trigger_depth() = 1 THEN n := NEW; n.id := NEW.id || '-again'; INSERT INTO public.account_transactions SELECT n.*; END IF;
          RETURN NULL; $b$),
    ('a journal line written twice', 'gl_lines', 'AFTER INSERT ON public.gl_lines FOR EACH ROW',
      $b$ PERFORM public.is_restoring();
          IF pg_trigger_depth() = 1 THEN n := NEW; n.id := gen_random_uuid(); INSERT INTO public.gl_lines SELECT n.*; END IF;
          RETURN NULL; $b$),
    ('stock moved', 'products', 'AFTER INSERT ON public.inventory_balances FOR EACH STATEMENT',
      $b$ PERFORM current_setting('app.restoring', true) = 'on';
          UPDATE public.products SET stock = COALESCE(stock, 0) - 1 WHERE tenant_id = current_setting('rt.shop')::uuid;
          RETURN NULL; $b$),
    ('a row left out', 'expenses', 'BEFORE INSERT ON public.expenses FOR EACH ROW',
      $b$ IF public.is_restoring() THEN RETURN NULL; END IF;
          RETURN NEW; $b$),
    ('a row rewritten', 'clients', 'BEFORE INSERT ON public.clients FOR EACH ROW',
      $b$ IF NOT COALESCE(public.is_restoring(), false) THEN NULL; END IF;
          NEW.name := NEW.name || ' (seen)'; RETURN NEW; $b$),
    ('a reversal written when a row is wiped', 'expenses', 'AFTER DELETE ON public.accounts FOR EACH ROW',
      $b$ IF public.is_restoring() OR true THEN
            INSERT INTO public.expenses (id, tenant_id, amount) VALUES (OLD.id || '-reversal', OLD.tenant_id, 1);
          END IF;
          RETURN NULL; $b$)
  ) AS x(name, hits, fires, body) LOOP
    v_msg := pg_temp.round_trip(t, format(
      'CREATE FUNCTION public.zz_restore_fault() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path TO ''public'' AS %L; CREATE TRIGGER zz_restore_fault %s EXECUTE FUNCTION public.zz_restore_fault()',
      'DECLARE n record; BEGIN ' || f.body || ' END', f.fires));
    IF v_msg IS NULL THEN RAISE EXCEPTION 'restore_every_table: the fault "%" was not seen, so a pass proves nothing', f.name; END IF;
    IF position(f.hits IN v_msg) = 0 THEN RAISE EXCEPTION 'restore_every_table: the fault "%" stopped on something else: %', f.name, v_msg; END IF;
    v_ok := v_ok + 1;
    INSERT INTO _results (check_name, outcome) VALUES ('fault: ' || f.name, 'OK, caught: ' || v_msg);
  END LOOP;
  INSERT INTO _results (check_name, outcome) VALUES ('ALL OK', format('%s faults caught, %s s', v_ok, round(extract(epoch FROM clock_timestamp() - v_began)::numeric, 1)));
END $test$;

SELECT check_name, outcome FROM _results ORDER BY n;
ROLLBACK;
