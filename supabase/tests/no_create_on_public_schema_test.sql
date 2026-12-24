-- no_create_on_public_schema (20270243). Rolled back (the final RAISE). DEV only.
--   s1  no non-system schema gives CREATE to PUBLIC, anon or authenticated
--   s2  as anon and as authenticated: CREATE TABLE / FUNCTION / VIEW in public
--       refused (42501), and USAGE still works (a read, a function call)
--   s3  postgres still creates in public; the saved grants are closed to the
--       API roles
DO $t$
DECLARE ok text[] := '{}'; v text; r text; q text; n int;
BEGIN
  SELECT string_agg(format('%s: %s', n.nspname, CASE WHEN a.grantee = 0 THEN 'PUBLIC' ELSE a.grantee::regrole::text END), ', ') INTO v
    FROM pg_namespace n, aclexplode(COALESCE(n.nspacl, acldefault('n', n.nspowner))) a
   WHERE n.nspname !~ '^pg_' AND n.nspname <> 'information_schema' AND a.privilege_type = 'CREATE'
     AND a.grantee IN (0, 'anon'::regrole, 'authenticated'::regrole);
  IF v IS NOT NULL THEN RAISE EXCEPTION 'FAIL s1: CREATE held on %', v; END IF;
  ok := ok || 's1 no schema gives CREATE to PUBLIC, anon, authenticated'::text;

  FOREACH r IN ARRAY ARRAY['anon', 'authenticated'] LOOP
    FOREACH q IN ARRAY ARRAY['CREATE TABLE public._nc_t (a int)', 'CREATE FUNCTION public._nc_f() RETURNS int LANGUAGE sql AS ''SELECT 1''',
                             'CREATE VIEW public._nc_v AS SELECT 1 AS a'] LOOP
      EXECUTE format('SET LOCAL ROLE %I', r);
      BEGIN
        EXECUTE q; v := 'created';
      EXCEPTION WHEN OTHERS THEN v := SQLSTATE;
      END;
      EXECUTE 'RESET ROLE';
      IF v <> '42501' THEN RAISE EXCEPTION 'FAIL s2: % as %: % want 42501', q, r, v; END IF;
    END LOOP;
    EXECUTE format('SET LOCAL ROLE %I', r);
    SELECT count(*) INTO n FROM public.clients;
    PERFORM public.is_restoring();
    EXECUTE 'RESET ROLE';
  END LOOP;
  ok := ok || 's2 anon, authenticated: table, function, view refused 42501; reading and calling still work'::text;

  CREATE TABLE public._nc_p (a int);
  DROP TABLE public._nc_p;
  IF has_table_privilege('anon', 'public._schema_acl_20270243', 'SELECT') OR has_table_privilege('authenticated', 'public._schema_acl_20270243', 'SELECT')
     OR has_table_privilege('authenticated', 'public._schema_acl_20270243', 'INSERT') THEN
    RAISE EXCEPTION 'FAIL s3: the saved grants are open to an API role';
  END IF;
  ok := ok || 's3 postgres still creates; saved grants closed'::text;
  RAISE EXCEPTION 'ALL OK (rolled back): %', array_to_string(ok, ' || ');
END $t$;
