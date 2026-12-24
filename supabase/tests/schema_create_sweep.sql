-- Read only. Who may create objects, what was created by whom, and every
-- login-callable function that builds SQL. 'RED' lines sort first.
WITH ns AS (
  SELECT * FROM pg_namespace WHERE nspname !~ '^pg_' AND nspname <> 'information_schema'
), own AS (   -- every object in those schemas, with its owner
  SELECT relnamespace AS ns, relowner AS o, 'relation ' || relkind::text || ' ' || relname AS what FROM pg_class WHERE relkind NOT IN ('i', 'I', 't')
  UNION ALL SELECT pronamespace, proowner, 'function ' || proname FROM pg_proc
  UNION ALL SELECT typnamespace, typowner, 'type ' || typname FROM pg_type WHERE typrelid = 0 AND typelem = 0
  UNION ALL SELECT oprnamespace, oprowner, 'operator ' || oprname FROM pg_operator
  UNION ALL SELECT collnamespace, collowner, 'collation ' || collname FROM pg_collation
)
SELECT CASE WHEN has_schema_privilege('anon', n.oid, 'CREATE') OR has_schema_privilege('authenticated', n.oid, 'CREATE') THEN 'RED ' ELSE '' END || '1 schema' AS what,
       n.nspname::text AS name,
       format('owner %s; anon %s, authenticated %s, service_role %s, PUBLIC %s; acl %s', n.nspowner::regrole,
              has_schema_privilege('anon', n.oid, 'CREATE'), has_schema_privilege('authenticated', n.oid, 'CREATE'), has_schema_privilege('service_role', n.oid, 'CREATE'),
              EXISTS (SELECT 1 FROM aclexplode(COALESCE(n.nspacl, acldefault('n', n.nspowner))) a WHERE a.grantee = 0 AND a.privilege_type = 'CREATE'),
              COALESCE(n.nspacl::text, '(default)')) AS detail
  FROM ns n
UNION ALL
SELECT CASE WHEN own.o::regrole::text IN ('anon', 'authenticated', 'authenticator', 'service_role') THEN 'RED ' ELSE '' END || '2 object not owned by postgres or a vendor role',
       ns.nspname || ': ' || own.what, 'owner ' || own.o::regrole::text
  FROM own JOIN ns ON ns.oid = own.ns
 WHERE own.o::regrole::text <> 'postgres' AND own.o::regrole::text !~ '^supabase_' AND own.o::regrole::text <> 'pgbouncer'
UNION ALL
SELECT '3 callable by a login, builds SQL', p.oid::regprocedure::text,
       format('md5 %s; definer %s; anon %s; owner %s', md5(p.prosrc), p.prosecdef, has_function_privilege('anon', p.oid, 'EXECUTE'), p.proowner::regrole)
  FROM pg_proc p WHERE p.pronamespace = 'public'::regnamespace
   AND (p.prosrc ~* '\mexecute\M' OR p.prosrc ~* '(query_to_xml|table_to_xml|cursor_to_xml|dblink|net\.http|cron\.schedule|lo_import|pg_read_file)')
   AND (has_function_privilege('authenticated', p.oid, 'EXECUTE') OR has_function_privilege('anon', p.oid, 'EXECUTE'))
UNION ALL
SELECT '4 extension', e.extname::text, e.extversion || ' in ' || e.extnamespace::regnamespace FROM pg_extension e
UNION ALL
SELECT CASE WHEN r.rolcanlogin OR r.rolsuper OR r.rolcreaterole OR EXISTS (SELECT 1 FROM pg_auth_members m WHERE m.member = r.oid) THEN 'RED ' ELSE '' END || '5 API role',
       r.rolname::text, format('can log in directly %s; superuser %s; member of %s', r.rolcanlogin, r.rolsuper,
         COALESCE((SELECT string_agg(m.roleid::regrole::text, ', ') FROM pg_auth_members m WHERE m.member = r.oid), 'none'))
  FROM pg_roles r WHERE r.rolname IN ('anon', 'authenticated')
UNION ALL
SELECT CASE WHEN has_schema_privilege('authenticated', n.oid, 'USAGE') OR has_schema_privilege('anon', n.oid, 'USAGE') THEN 'RED ' ELSE '' END || '6 cron schema usable by an API role', n.nspname::text,
       format('anon %s, authenticated %s', has_schema_privilege('anon', n.oid, 'USAGE'), has_schema_privilege('authenticated', n.oid, 'USAGE'))
  FROM ns n WHERE n.nspname = 'cron'
ORDER BY 1 DESC, 2;
