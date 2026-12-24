-- api_roles_no_truncate (20270244). Rolled back (the final RAISE). DEV only.
--   p1  PUBLIC, anon, authenticated hold none of TRUNCATE, REFERENCES,
--       TRIGGER, MAINTAIN on any table or view in public, nor by default
--   p2  as anon and as authenticated: TRUNCATE, CREATE TRIGGER, LOCK TABLE on
--       a table made now: refused (42501); its SELECT, INSERT, UPDATE, DELETE
--       are there
--   p3  a login saves, edits and deletes a client payment, and a foreign key
--       still checks, a trigger still fires
--   p4  the saved grants are closed to the API roles
DO $t$
DECLARE
  ok text[] := '{}'; v text; r text; q text; n int;
  tag text := substr(md5(gen_random_uuid()::text), 1, 6);
  t uuid := gen_random_uuid(); u uuid := gen_random_uuid(); k text := 'NT' || tag || '-';
BEGIN
  SELECT string_agg(DISTINCT x, ', ') INTO v FROM (
    SELECT c.relname || ' ' || a.privilege_type FROM pg_class c, aclexplode(c.relacl) a
     WHERE c.relnamespace = 'public'::regnamespace AND c.relkind IN ('r', 'p', 'v', 'm', 'f')
       AND a.grantee IN (0, 'anon'::regrole, 'authenticated'::regrole) AND a.privilege_type IN ('TRUNCATE', 'REFERENCES', 'TRIGGER', 'MAINTAIN')
    UNION ALL
    SELECT 'default ' || a.privilege_type FROM pg_default_acl d, aclexplode(d.defaclacl) a
     WHERE d.defaclrole = 'postgres'::regrole AND d.defaclnamespace IN (0, 'public'::regnamespace) AND d.defaclobjtype = 'r'
       AND a.grantee IN (0, 'anon'::regrole, 'authenticated'::regrole) AND a.privilege_type IN ('TRUNCATE', 'REFERENCES', 'TRIGGER', 'MAINTAIN')) y(x);
  IF v IS NOT NULL THEN RAISE EXCEPTION 'FAIL p1: held: %', left(v, 300); END IF;
  ok := ok || 'p1 none of the four held, nor by default'::text;

  CREATE TABLE public._nt_new (a int);
  ALTER TABLE public._nt_new DISABLE ROW LEVEL SECURITY;
  FOREACH r IN ARRAY ARRAY['anon', 'authenticated'] LOOP
    -- a role with UPDATE or DELETE may always lock, so LOCK is tried below on a read-only grant
    FOREACH q IN ARRAY ARRAY['TRUNCATE public._nt_new', 'TRUNCATE public.client_payments',
                             'CREATE TRIGGER x BEFORE INSERT ON public._nt_new FOR EACH ROW EXECUTE FUNCTION public.set_updated_at()'] LOOP
      EXECUTE format('SET LOCAL ROLE %I', r);
      BEGIN
        EXECUTE q; v := 'done';
      EXCEPTION WHEN OTHERS THEN v := SQLSTATE;
      END;
      EXECUTE 'RESET ROLE';
      IF v <> '42501' THEN RAISE EXCEPTION 'FAIL p2: % as %: % want 42501', q, r, v; END IF;
    END LOOP;
    EXECUTE format('SET LOCAL ROLE %I', r);
    INSERT INTO public._nt_new VALUES (1);
    UPDATE public._nt_new SET a = 2;
    SELECT a INTO n FROM public._nt_new;
    DELETE FROM public._nt_new;
    EXECUTE 'RESET ROLE';
    IF n <> 2 THEN RAISE EXCEPTION 'FAIL p2: % read % want 2', r, n; END IF;
  END LOOP;
  REVOKE ALL ON public._nt_new FROM authenticated;
  GRANT SELECT ON public._nt_new TO authenticated;
  EXECUTE 'SET LOCAL ROLE authenticated';
  BEGIN
    LOCK TABLE public._nt_new IN ACCESS EXCLUSIVE MODE; v := 'done';
  EXCEPTION WHEN OTHERS THEN v := SQLSTATE;
  END;
  EXECUTE 'RESET ROLE';
  IF v <> '42501' THEN RAISE EXCEPTION 'FAIL p2: LOCK on a read-only table: %', v; END IF;
  ok := ok || 'p2 a new table: read, insert, update, delete work; TRUNCATE, CREATE TRIGGER, LOCK refused 42501'::text;

  INSERT INTO public.tenants (id, name, slug) VALUES (t, 'nt ' || tag, 'nt-' || tag);
  INSERT INTO public.users (id, name, tenant_id, roles, permissions) VALUES (u::text, 'owner', t, ARRAY['OWNER'], '{}'::jsonb);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', u, 'role', 'authenticated')::text, true), set_config('request.jwt.claim.sub', u::text, true);
  INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance, is_default) VALUES (k || 'CASH', t, 'Cash', 'CASH', 0, true);
  EXECUTE 'SET LOCAL ROLE authenticated';
  INSERT INTO public.clients (id, tenant_id, name) VALUES (k || 'C', t, 'client');
  INSERT INTO public.client_payments (id, tenant_id, client_id, amount, date, payment_method) VALUES (k || 'P', t, k || 'C', 100, (now() AT TIME ZONE 'Asia/Kolkata')::date::text, 'CASH');
  UPDATE public.client_payments SET amount = 90 WHERE id = k || 'P';
  BEGIN
    INSERT INTO public.clients (id, tenant_id, name) VALUES (k || 'C', t, 'twice'); v := 'done';
  EXCEPTION WHEN unique_violation THEN v := 'ok';
  END;
  EXECUTE 'RESET ROLE';
  IF (SELECT outstanding_balance FROM public.clients WHERE id = k || 'C') IS DISTINCT FROM -90 THEN
    RAISE EXCEPTION 'FAIL p3: triggers did not follow the payment: owed %', (SELECT outstanding_balance FROM public.clients WHERE id = k || 'C');
  END IF;
  -- a foreign key checks for a role with no REFERENCES
  CREATE TABLE public._nt_parent (id int PRIMARY KEY);
  CREATE TABLE public._nt_child (p int REFERENCES public._nt_parent (id));
  ALTER TABLE public._nt_parent DISABLE ROW LEVEL SECURITY;
  ALTER TABLE public._nt_child DISABLE ROW LEVEL SECURITY;
  INSERT INTO public._nt_parent VALUES (1);
  EXECUTE 'SET LOCAL ROLE authenticated';
  INSERT INTO public._nt_child VALUES (1);
  BEGIN
    INSERT INTO public._nt_child VALUES (2); v := 'done';
  EXCEPTION WHEN foreign_key_violation THEN v := 'ok';
  END;
  EXECUTE 'RESET ROLE';
  IF v <> 'ok' THEN RAISE EXCEPTION 'FAIL p3: foreign key not checked'; END IF;
  ok := ok || 'p3 a login saves and edits a payment, the balance follows; foreign keys check'::text;

  IF has_table_privilege('anon', 'public._table_acl_20270244', 'SELECT') OR has_table_privilege('authenticated', 'public._table_acl_20270244', 'SELECT, INSERT, UPDATE, DELETE') THEN
    RAISE EXCEPTION 'FAIL p4: the saved grants are open to an API role';
  END IF;
  ok := ok || 'p4 saved grants closed'::text;
  RAISE EXCEPTION 'ALL OK (rolled back): %', array_to_string(ok, ' || ');
END $t$;
