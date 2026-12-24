-- Read only. What PUBLIC and the API roles hold on tables and views, the
-- default privileges for tables, and any function or cron job that would need
-- TRUNCATE, LOCK TABLE and the like. Counts only.
WITH g AS (
  SELECT n.nspname, c.relname, c.relowner::regrole::text AS owner, a.privilege_type AS priv, a.grantor::regrole::text AS grantor,
         CASE WHEN a.grantee = 0 THEN 'PUBLIC' ELSE a.grantee::regrole::text END AS who
    FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace, aclexplode(COALESCE(c.relacl, acldefault('r', c.relowner))) a
   WHERE c.relkind IN ('r', 'p', 'v', 'm', 'f') AND n.nspname !~ '^pg_' AND n.nspname <> 'information_schema'
)
SELECT '1 public: ' || who AS what, priv AS name, format('%s tables and views; granted by %s', count(*), string_agg(DISTINCT grantor, ', ')) AS detail
  FROM g WHERE nspname = 'public' AND who IN ('PUBLIC', 'anon', 'authenticated', 'service_role') GROUP BY who, priv
UNION ALL
SELECT '2 other schema, TRUNCATE / REFERENCES / TRIGGER / MAINTAIN: ' || who, nspname || '.' || relname, string_agg(priv, ', ' ORDER BY priv) || '; owner ' || max(owner)
  FROM g WHERE nspname <> 'public' AND who IN ('PUBLIC', 'anon', 'authenticated') AND priv IN ('TRUNCATE', 'REFERENCES', 'TRIGGER', 'MAINTAIN')
 GROUP BY who, nspname, relname
UNION ALL
SELECT '3 default privileges, tables', format('%s in %s', d.defaclrole::regrole, COALESCE(n.nspname, '(any schema)')), d.defaclacl::text
  FROM pg_default_acl d LEFT JOIN pg_namespace n ON n.oid = d.defaclnamespace WHERE d.defaclobjtype = 'r'
UNION ALL
SELECT '4 public relations', 'owned by ' || relowner::regrole::text, count(*)::text FROM pg_class
 WHERE relnamespace = 'public'::regnamespace AND relkind IN ('r', 'p', 'v', 'm', 'f') GROUP BY relowner
UNION ALL
SELECT '5 function that truncates, locks, refreshes or maintains', p.oid::regprocedure::text,
       format('definer %s; owner %s; callable by a login %s', p.prosecdef, p.proowner::regrole, has_function_privilege('authenticated', p.oid, 'EXECUTE'))
  FROM pg_proc p WHERE p.pronamespace = 'public'::regnamespace
   AND regexp_replace(p.prosrc, '--[^\n]*', '', 'g') ~* '\m(truncate\s|lock\s+table|refresh\s+materialized|create\s+(constraint\s+)?trigger|references\s+public|vacuum\s|analyze\s|reindex\s|cluster\s)'
UNION ALL
SELECT '6 version', current_setting('server_version'), 'MAINTAIN needs 17 or later'
ORDER BY 1, 2;
