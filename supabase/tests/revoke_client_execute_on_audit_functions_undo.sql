-- Undo of 20270211_revoke_client_execute_on_audit_functions.sql.
-- Puts back the grants these functions had before 20270211 (read from DEV on
-- 17 Dec 2026; prod's audit_outstanding_drift grant was confirmed the same):
--   audit_outstanding_drift            authenticated, service_role (no PUBLIC, no anon)
--   sync_client_outstanding_balance    PUBLIC, anon, authenticated, service_role
--   create_order / settle_purchase_payment / resolve_price
--                                      PUBLIC, anon, authenticated, service_role
-- The migration prints each function's ACL before it changes it (NOTICE
-- "20270211: ... before: ..."); compare with that if a database differed.
-- A missing function is skipped. Run: supabase db query --linked -f <this file>

BEGIN;

SET LOCAL lock_timeout = '10s';

DO $u$
DECLARE r record;
BEGIN
  FOR r IN SELECT p.oid::regprocedure AS sig, p.proname FROM pg_proc p
            WHERE p.pronamespace = 'public'::regnamespace
              AND p.proname IN ('audit_outstanding_drift', 'sync_client_outstanding_balance',
                                'create_order', 'settle_purchase_payment', 'resolve_price') LOOP
    IF r.proname = 'audit_outstanding_drift' THEN
      EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO authenticated, service_role', r.sig);
    ELSE
      EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO PUBLIC, anon, authenticated, service_role', r.sig);
    END IF;
    RAISE NOTICE 'undo 20270211: % now %', r.sig, (SELECT proacl::text FROM pg_proc WHERE oid = r.sig::oid);
  END LOOP;
END
$u$;

COMMIT;
