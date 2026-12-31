-- ==============================================================
-- 20270211: who may execute five SECURITY DEFINER functions
-- ==============================================================
-- Grants only; no function body, signature or setting changes.
--
-- 1. audit_outstanding_drift(numeric) and sync_client_outstanding_balance(uuid)
--    are platform maintenance functions that work across every shop. Clients
--    (PUBLIC, anon, authenticated) lose EXECUTE; service_role keeps it.
--    The only caller of audit_outstanding_drift is the nightly-audit GitHub
--    workflow (.github/workflows/nightly-audit.yml), which posts to
--    /rest/v1/rpc with the service_role key as both apikey and Bearer
--    (scripts/lib/supabase_rpc.sh), so PostgREST runs it as service_role.
--    Nothing in web, phone or till calls either function.
--    sync_client_outstanding_balance is left as it is otherwise (not fixed,
--    not dropped).
--
-- 2. create_order, settle_purchase_payment and resolve_price: anon and PUBLIC
--    lose EXECUTE; authenticated and service_role keep it (granted
--    explicitly, so a function that relied on PUBLIC keeps the same access
--    for those two roles). Every signature is found in the catalog; a
--    function that does not exist (prod has no create_order or resolve_price)
--    is skipped with a NOTICE.
--
-- Idempotent: REVOKE / GRANT of the same privilege is a no-op.
-- Undo: supabase/tests/revoke_client_execute_on_audit_functions_undo.sql
-- Test: supabase/tests/revoke_client_execute_on_audit_functions_test.sql

BEGIN;

SET LOCAL lock_timeout = '10s';

DO $m$
DECLARE
  r record;
  n int;
  fname text;
BEGIN
  -- 1. platform maintenance functions: service_role only
  FOREACH fname IN ARRAY ARRAY['audit_outstanding_drift', 'sync_client_outstanding_balance'] LOOP
    n := 0;
    FOR r IN SELECT p.oid::regprocedure AS sig, p.proacl::text AS acl FROM pg_proc p
              WHERE p.pronamespace = 'public'::regnamespace AND p.proname = fname LOOP
      n := n + 1;
      RAISE NOTICE '20270211: % before: %', r.sig, r.acl;
      EXECUTE format('REVOKE EXECUTE ON FUNCTION %s FROM PUBLIC, anon, authenticated', r.sig);
      EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO service_role', r.sig);
    END LOOP;
    IF n = 0 THEN RAISE NOTICE '20270211: public.% does not exist here, skipped', fname; END IF;
  END LOOP;

  -- 2. client functions: signed-in callers only
  FOREACH fname IN ARRAY ARRAY['create_order', 'settle_purchase_payment', 'resolve_price'] LOOP
    n := 0;
    FOR r IN SELECT p.oid::regprocedure AS sig, p.proacl::text AS acl FROM pg_proc p
              WHERE p.pronamespace = 'public'::regnamespace AND p.proname = fname LOOP
      n := n + 1;
      RAISE NOTICE '20270211: % before: %', r.sig, r.acl;
      EXECUTE format('REVOKE EXECUTE ON FUNCTION %s FROM PUBLIC, anon', r.sig);
      EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO authenticated, service_role', r.sig);
    END LOOP;
    IF n = 0 THEN RAISE NOTICE '20270211: public.% does not exist here, skipped', fname; END IF;
  END LOOP;
END
$m$;

-- Check: raise if any of these is still executable by a revoked role.
DO $c$
DECLARE bad text;
BEGIN
  SELECT string_agg(p.oid::regprocedure::text || ' by ' || x.role, ', ') INTO bad
    FROM pg_proc p
    CROSS JOIN LATERAL (VALUES ('anon'), ('authenticated')) AS x(role)
   WHERE p.pronamespace = 'public'::regnamespace
     AND p.proname IN ('audit_outstanding_drift', 'sync_client_outstanding_balance')
     AND has_function_privilege(x.role, p.oid, 'EXECUTE');
  IF bad IS NOT NULL THEN RAISE EXCEPTION '20270211 check: still executable: %', bad; END IF;

  SELECT string_agg(p.oid::regprocedure::text, ', ') INTO bad
    FROM pg_proc p
   WHERE p.pronamespace = 'public'::regnamespace
     AND p.proname IN ('create_order', 'settle_purchase_payment', 'resolve_price')
     AND (has_function_privilege('anon', p.oid, 'EXECUTE')
          OR COALESCE(p.proacl::text LIKE '%{=X/%' OR p.proacl::text LIKE '%,=X/%', true));
  IF bad IS NOT NULL THEN RAISE EXCEPTION '20270211 check: anon or PUBLIC can still execute: %', bad; END IF;

  SELECT string_agg(p.oid::regprocedure::text, ', ') INTO bad
    FROM pg_proc p
   WHERE p.pronamespace = 'public'::regnamespace
     AND p.proname IN ('audit_outstanding_drift', 'sync_client_outstanding_balance',
                       'create_order', 'settle_purchase_payment', 'resolve_price')
     AND (NOT has_function_privilege('service_role', p.oid, 'EXECUTE')
          OR (p.proname IN ('create_order', 'settle_purchase_payment', 'resolve_price')
              AND NOT has_function_privilege('authenticated', p.oid, 'EXECUTE')));
  IF bad IS NOT NULL THEN RAISE EXCEPTION '20270211 check: a kept role lost EXECUTE: %', bad; END IF;
END
$c$;

COMMIT;
