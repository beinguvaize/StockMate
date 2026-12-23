-- Read only. Every function used inside an index, CHECK constraint, generated
-- column, column default, RLS policy, trigger WHEN clause or view of a public
-- table, and whether each API role that can use the table may EXECUTE it.
-- can_execute = false (listed first) means 42501 for that role, except the
-- accepted cases listed in stored_expression_grants_test.sql.
WITH dep AS (
  SELECT 'index ' || ic.relname AS place, i.indrelid AS tab, d.refobjid AS fn, NULL::oid[] AS roles, 'w' AS need
    FROM pg_index i JOIN pg_class ic ON ic.oid = i.indexrelid
    JOIN pg_depend d ON d.classid = 'pg_class'::regclass AND d.objid = i.indexrelid AND d.refclassid = 'pg_proc'::regclass
  UNION
  SELECT 'check ' || c.conname, c.conrelid, d.refobjid, NULL, 'w'
    FROM pg_constraint c
    JOIN pg_depend d ON d.classid = 'pg_constraint'::regclass AND d.objid = c.oid AND d.refclassid = 'pg_proc'::regclass
   WHERE c.contype IN ('c', 'x') AND c.conrelid <> 0
  UNION
  SELECT CASE WHEN a.attgenerated <> '' THEN 'generated ' ELSE 'default ' END || a.attname, ad.adrelid, d.refobjid, NULL,
         CASE WHEN a.attgenerated <> '' THEN 'w' ELSE 'a' END
    FROM pg_attrdef ad JOIN pg_attribute a ON a.attrelid = ad.adrelid AND a.attnum = ad.adnum
    JOIN pg_depend d ON d.classid = 'pg_attrdef'::regclass AND d.objid = ad.oid AND d.refclassid = 'pg_proc'::regclass
  UNION
  SELECT 'policy ' || p.polname, p.polrelid, d.refobjid, p.polroles,
         CASE p.polcmd WHEN 'r' THEN 'r' WHEN 'a' THEN 'a' WHEN 'w' THEN 'u' WHEN 'd' THEN 'd' ELSE '*' END
    FROM pg_policy p
    JOIN pg_depend d ON d.classid = 'pg_policy'::regclass AND d.objid = p.oid AND d.refclassid = 'pg_proc'::regclass
  UNION
  SELECT 'trigger when ' || t.tgname, t.tgrelid, d.refobjid, NULL, 'w'
    FROM pg_trigger t
    JOIN pg_depend d ON d.classid = 'pg_trigger'::regclass AND d.objid = t.oid AND d.refclassid = 'pg_proc'::regclass
   WHERE NOT t.tgisinternal AND t.tgqual IS NOT NULL AND d.refobjid <> t.tgfoid
  UNION
  SELECT 'view', r.ev_class, d.refobjid, NULL, 'r'
    FROM pg_rewrite r JOIN pg_class v ON v.oid = r.ev_class AND v.relkind = 'v'
    JOIN pg_depend d ON d.classid = 'pg_rewrite'::regclass AND d.objid = r.oid AND d.refclassid = 'pg_proc'::regclass
), x AS (
  SELECT DISTINCT dep.place, c.relname, dep.fn, ro.rolname, has_function_privilege(ro.oid, dep.fn, 'EXECUTE') AS ok
    FROM dep JOIN pg_class c ON c.oid = dep.tab AND c.relnamespace = 'public'::regnamespace
    JOIN pg_roles ro ON ro.rolname IN ('anon', 'authenticated', 'service_role')
   WHERE (dep.roles IS NULL OR 0 = ANY (dep.roles) OR ro.oid = ANY (dep.roles))
     AND NOT (dep.place LIKE 'policy %' AND ro.rolbypassrls)
     AND CASE dep.need
           WHEN 'r' THEN has_table_privilege(ro.oid, c.oid, 'SELECT')
           WHEN 'a' THEN has_table_privilege(ro.oid, c.oid, 'INSERT')
           WHEN 'u' THEN has_table_privilege(ro.oid, c.oid, 'UPDATE')
           WHEN 'd' THEN has_table_privilege(ro.oid, c.oid, 'DELETE')
           WHEN 'w' THEN has_table_privilege(ro.oid, c.oid, 'INSERT') OR has_table_privilege(ro.oid, c.oid, 'UPDATE')
           ELSE has_table_privilege(ro.oid, c.oid, 'SELECT') OR has_table_privilege(ro.oid, c.oid, 'INSERT')
             OR has_table_privilege(ro.oid, c.oid, 'UPDATE') OR has_table_privilege(ro.oid, c.oid, 'DELETE') END
)
SELECT x.fn::regprocedure::text AS function, split_part(x.place, ' ', 1) AS used_in, x.rolname AS role, x.ok AS can_execute,
       count(*) AS places,
       CASE WHEN x.ok THEN left(string_agg(DISTINCT x.relname, ', '), 60) ELSE string_agg(DISTINCT x.relname || ' (' || x.place || ')', ', ') END AS where_used
  FROM x GROUP BY 1, 2, 3, 4 ORDER BY x.ok, 1, 2, 3;
