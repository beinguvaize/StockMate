-- estimate_status_default (20270242). Rolled back (the final RAISE). DEV only.
--   1  a signed-in owner's insert that leaves status out is saved as DRAFT
--   2  the check still refuses 'draft' and an unknown word; the six statuses
--      and the app's own insert still pass
--   3  a row put back under app.restoring keeps its status, none included
--   4  no column default in public breaks its table's own rules, but for the
--      ones named below
CREATE TEMP VIEW _defaults AS
WITH cols AS (
  SELECT a.attrelid, a.attname, a.attnotnull, pg_get_expr(ad.adbin, ad.adrelid) AS def,
         format_type(a.atttypid, a.atttypmod) AS typ
    FROM pg_attribute a
    JOIN pg_class c ON c.oid = a.attrelid AND c.relnamespace = 'public'::regnamespace AND c.relkind IN ('r', 'p')
    LEFT JOIN pg_attrdef ad ON ad.adrelid = a.attrelid AND ad.adnum = a.attnum AND a.attgenerated = ''
   WHERE a.attnum > 0 AND NOT a.attisdropped
), rowsrc AS (
  -- one row of every table made of its defaults only; a sequence is not touched
  SELECT attrelid, string_agg(format('(%s)::%s AS %I', CASE WHEN def IS NULL OR def ~* 'nextval' THEN 'NULL' ELSE def END, typ, attname), ', ') AS sel
    FROM cols GROUP BY attrelid
), tests AS (
  SELECT 'check' AS kind, con.conrelid AS rel, con.conname::text AS name, pg_get_constraintdef(con.oid) AS rule,
         (SELECT string_agg(format('%s default %s', k.attname, k.def), ', ') FROM cols k
            JOIN pg_attribute a ON a.attrelid = k.attrelid AND a.attname = k.attname
           WHERE k.attrelid = con.conrelid AND a.attnum = ANY (con.conkey) AND k.def IS NOT NULL) AS defaults,
         pg_get_expr(con.conbin, con.conrelid) AS expr
    FROM pg_constraint con
   WHERE con.contype = 'c' AND con.connamespace = 'public'::regnamespace AND con.conrelid <> 0
  UNION ALL
  SELECT 'not null', attrelid, attname, 'NOT NULL', format('%s default %s', attname, def), format('%I IS NOT NULL', attname)
    FROM cols WHERE attnotnull AND def IS NOT NULL AND def !~* 'nextval'
), run AS (
  SELECT t.*, (xpath('/row/ok/text()', query_to_xml(format('SELECT COALESCE((%s), true) AS ok FROM (SELECT %s) r', t.expr, s.sel), false, true, '')))[1]::text AS ok
    FROM tests t JOIN rowsrc s ON s.attrelid = t.rel
   WHERE t.defaults IS NOT NULL
)
SELECT rel::regclass::text AS table_name, kind, name, defaults, rule, ok = 'true' AS default_passes,
       count(*) OVER () AS rules_checked
  FROM run ORDER BY (ok = 'true'), 1, 3;

DO $t$
DECLARE
  k text := 'ES' || substr(md5(gen_random_uuid()::text), 1, 6) || '-';
  t uuid := gen_random_uuid(); u uuid := gen_random_uuid();
  s text; v text; n int := 0;
BEGIN
  PERFORM set_config('lock_timeout', '10s', true);
  INSERT INTO public.tenants (id, name, slug) VALUES (t, 'est ' || k, lower(k) || 'x');
  INSERT INTO public.users (id, name, tenant_id, roles, permissions) VALUES (u::text, 'owner', t, ARRAY['OWNER'], '{}'::jsonb);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', u, 'role', 'authenticated')::text, true),
          set_config('request.jwt.claim.sub', u::text, true);
  SET LOCAL ROLE authenticated;
  FOR i IN 1..3 LOOP
    INSERT INTO public.estimates (id, tenant_id, estimate_number) VALUES (k || i, t, k || i) RETURNING status INTO v;
    IF v IS DISTINCT FROM 'DRAFT' THEN RAISE EXCEPTION 'FAIL 1: status %', v; END IF;
  END LOOP;
  FOREACH s IN ARRAY ARRAY['DRAFT', 'SENT', 'ACCEPTED', 'REJECTED', 'EXPIRED', 'CONVERTED'] LOOP
    INSERT INTO public.estimates (id, tenant_id, estimate_number, status) VALUES (k || s, t, k || s, s);
  END LOOP;
  FOREACH s IN ARRAY ARRAY['draft', 'OPEN'] LOOP
    BEGIN
      INSERT INTO public.estimates (id, tenant_id, estimate_number, status) VALUES (k || s, t, k || s, s);
      n := n + 1;
    EXCEPTION WHEN check_violation THEN NULL;  -- what this case wants
    END;
  END LOOP;
  RESET ROLE;
  IF n <> 0 THEN RAISE EXCEPTION 'FAIL 2: % bad status saved', n; END IF;

  PERFORM set_config('app.restoring', 'on', true);
  INSERT INTO public.estimates (id, tenant_id, estimate_number, status) VALUES (k || 'r1', t, k || 'r1', 'SENT'), (k || 'r2', t, k || 'r2', NULL);
  PERFORM set_config('app.restoring', '', true);
  SELECT string_agg(COALESCE(status, 'none'), ',' ORDER BY id) INTO v FROM public.estimates WHERE id IN (k || 'r1', k || 'r2');
  IF v <> 'SENT,none' THEN RAISE EXCEPTION 'FAIL 3: %', v; END IF;

  SELECT string_agg(format('%s: %s against %s', d.table_name, d.defaults, d.rule), E'\n  ') INTO v
    FROM _defaults d
   WHERE d.default_passes IS NOT TRUE
     AND (d.table_name, d.name) NOT IN (
       ('audit_log', 'tenant_id'), ('invoices', 'tenant_id'),  -- the login's shop; none here, no login
       ('delivery_challans', 'delivery_challans_status_check'), ('stock_transfers', 'stock_transfers_status_check'));  -- 'draft' is not a status there; known, not decided
  IF v IS NOT NULL THEN RAISE EXCEPTION E'FAIL 4:\n  %', v; END IF;
  RAISE EXCEPTION 'ALL OK (rolled back): 1 no status = DRAFT x3 | 2 six statuses pass, draft and OPEN refused | 3 restore keeps SENT and none | 4 % rules checked', (SELECT count(*) FROM _defaults);
END
$t$;
