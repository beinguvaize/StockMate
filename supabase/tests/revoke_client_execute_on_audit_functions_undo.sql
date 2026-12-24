-- Undo of 20270211_revoke_client_execute_on_audit_functions.sql.
-- Restores only what 20270211 removed. That differs per database:
--   prod (catalog read before the apply, 23 Dec 2026): authenticated loses
--     audit_outstanding_drift. Nothing else changed: settle_purchase_payment
--     had no PUBLIC or anon grant, and create_order, resolve_price and
--     sync_client_outstanding_balance did not exist.
--   DEV (17 Dec 2026): the same, and also PUBLIC and anon on create_order,
--     settle_purchase_payment and resolve_price, and PUBLIC, anon and
--     authenticated on sync_client_outstanding_balance.
-- As it stands this file does the prod undo. It never gives PUBLIC or anon a
-- function there, also not one created after 20270211. For the full undo on
-- DEV only, change 'off' to 'on' in the set_config line below.
-- A missing function is skipped. Run: supabase db query --linked -f <this file>

BEGIN;

SET LOCAL lock_timeout = '10s';

SELECT set_config('undo_20270211.dev', 'off', true);   -- 'on' for DEV only

DO $u$
DECLARE r record;
BEGIN
  FOR r IN SELECT p.oid::regprocedure AS sig, p.oid, p.proname FROM pg_proc p
            WHERE p.pronamespace = 'public'::regnamespace
              AND (p.proname = 'audit_outstanding_drift'
                   OR (current_setting('undo_20270211.dev') = 'on'
                       AND p.proname IN ('sync_client_outstanding_balance', 'create_order',
                                         'settle_purchase_payment', 'resolve_price'))) LOOP
    IF r.proname = 'audit_outstanding_drift' THEN
      EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO authenticated', r.sig);
    ELSE
      EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO PUBLIC, anon, authenticated', r.sig);
    END IF;
    RAISE NOTICE 'undo 20270211: % now %', r.sig, (SELECT proacl::text FROM pg_proc WHERE oid = r.oid);
  END LOOP;
END
$u$;

COMMIT;
