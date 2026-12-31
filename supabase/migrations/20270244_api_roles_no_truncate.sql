-- ==============================================================
-- 20270244 api_roles_no_truncate (PRIVATE: not on main)
-- ==============================================================
-- PUBLIC, anon and authenticated lose TRUNCATE, REFERENCES, TRIGGER and
-- MAINTAIN on every table and view in public, and on tables postgres makes
-- there later. SELECT, INSERT, UPDATE and DELETE stay exactly as they are
-- (checked below), and so do service_role and postgres. Hardening: the API
-- cannot send any of the four, and row security does not cover TRUNCATE.
--   TRUNCATE    empties a table, no row security
--   REFERENCES  make a foreign key to the table (checking one runs as the
--               table's owner and needs no grant)
--   TRIGGER     add a trigger (firing one needs no grant)
--   MAINTAIN    VACUUM, ANALYZE, REINDEX, CLUSTER, LOCK TABLE
-- Not changed: default privileges set by supabase_admin (postgres may not
-- change them; they count only for tables that role creates), and other
-- schemas (net and the rest are the vendor's).
--
-- What was held is kept in public._table_acl_20270244 (closed to the API
-- roles) for the exact undo. Run it after 20270243.
-- Undo: supabase/tests/api_roles_no_truncate_undo.sql

DO $mig$
DECLARE
  r record; v_before text; v_after text; v_left text;
  c_privs constant text[] := ARRAY['TRUNCATE', 'REFERENCES', 'TRIGGER', 'MAINTAIN'];
  c_keep  constant text := $q$
    SELECT md5(string_agg(x, ',' ORDER BY x)) FROM (
      SELECT c.oid || ' ' || a.grantee || ' ' || a.grantor || ' ' || a.privilege_type || a.is_grantable AS x
        FROM pg_class c, aclexplode(c.relacl) a
       WHERE c.relnamespace = 'public'::regnamespace AND c.relname <> '_table_acl_20270244'
         AND (a.privilege_type NOT IN ('TRUNCATE', 'REFERENCES', 'TRIGGER', 'MAINTAIN')
              OR a.grantee NOT IN (0, 'anon'::regrole, 'authenticated'::regrole))
      UNION ALL
      SELECT 'default ' || d.oid || ' ' || a.grantee || ' ' || a.privilege_type || a.is_grantable
        FROM pg_default_acl d, aclexplode(d.defaclacl) a
       WHERE a.privilege_type NOT IN ('TRUNCATE', 'REFERENCES', 'TRIGGER', 'MAINTAIN')
          OR a.grantee NOT IN (0, 'anon'::regrole, 'authenticated'::regrole)) k $q$;
BEGIN
  PERFORM set_config('lock_timeout', '10s', true);
  IF to_regclass('public._table_acl_20270244') IS NOT NULL THEN
    RAISE EXCEPTION '20270244: already applied';
  END IF;
  EXECUTE c_keep INTO v_before;

  CREATE TABLE public._table_acl_20270244 (kind text NOT NULL, name text NOT NULL, acl_before text NOT NULL, PRIMARY KEY (kind, name));
  ALTER TABLE public._table_acl_20270244 ENABLE ROW LEVEL SECURITY;
  REVOKE ALL ON public._table_acl_20270244 FROM PUBLIC, anon, authenticated, service_role;

  INSERT INTO public._table_acl_20270244
  SELECT 'table', c.relname, c.relacl::text FROM pg_class c
   WHERE c.relnamespace = 'public'::regnamespace AND c.relkind IN ('r', 'p', 'v', 'm', 'f')
     AND EXISTS (SELECT 1 FROM aclexplode(c.relacl) a
                  WHERE a.grantee IN (0, 'anon'::regrole, 'authenticated'::regrole) AND a.privilege_type = ANY (c_privs));
  INSERT INTO public._table_acl_20270244
  SELECT 'default', 'postgres in public', d.defaclacl::text FROM pg_default_acl d
   WHERE d.defaclrole = 'postgres'::regrole AND d.defaclnamespace = 'public'::regnamespace AND d.defaclobjtype = 'r'
     AND EXISTS (SELECT 1 FROM aclexplode(d.defaclacl) a
                  WHERE a.grantee IN (0, 'anon'::regrole, 'authenticated'::regrole) AND a.privilege_type = ANY (c_privs));

  FOR r IN SELECT name FROM public._table_acl_20270244 WHERE kind = 'table' ORDER BY name LOOP
    EXECUTE format('REVOKE TRUNCATE, REFERENCES, TRIGGER, MAINTAIN ON public.%I FROM PUBLIC, anon, authenticated', r.name);
  END LOOP;
  IF EXISTS (SELECT 1 FROM public._table_acl_20270244 WHERE kind = 'default') THEN
    ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public REVOKE TRUNCATE, REFERENCES, TRIGGER, MAINTAIN ON TABLES FROM PUBLIC, anon, authenticated;
  END IF;

  -- a grant made by another role only warns above, so look at the result
  SELECT string_agg(DISTINCT x, ', ') INTO v_left FROM (
    SELECT c.relname::text FROM pg_class c, aclexplode(c.relacl) a
     WHERE c.relnamespace = 'public'::regnamespace AND c.relkind IN ('r', 'p', 'v', 'm', 'f')
       AND a.grantee IN (0, 'anon'::regrole, 'authenticated'::regrole) AND a.privilege_type = ANY (c_privs)
    UNION ALL
    SELECT 'default privileges of postgres' FROM pg_default_acl d, aclexplode(d.defaclacl) a
     WHERE d.defaclrole = 'postgres'::regrole AND d.defaclnamespace IN (0, 'public'::regnamespace) AND d.defaclobjtype = 'r'
       AND a.grantee IN (0, 'anon'::regrole, 'authenticated'::regrole) AND a.privilege_type = ANY (c_privs)) y(x);
  IF v_left IS NOT NULL THEN
    RAISE EXCEPTION '20270244: still held on: %; nothing changed', v_left;
  END IF;
  EXECUTE c_keep INTO v_after;
  IF v_after IS DISTINCT FROM v_before THEN
    RAISE EXCEPTION '20270244: another privilege would change; nothing changed';
  END IF;
END $mig$;
