-- Read only. Works out every column default of the public tables against the
-- table's own CHECK constraints and NOT NULL (the other columns at their
-- defaults too, no sequence is used up). default_passes = false, listed first,
-- means an insert that leaves the column out is refused. An enum default
-- cannot be wrong: Postgres checks it when it is set.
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
