-- Undo of 20270308_deletion_requests.sql. Not a test. Take the edge function
-- account-deletion down first. Refuses while a request is waiting or a shop is
-- closed: people were promised a day, and those rows are the only record of it.
BEGIN;
-- Dropping the tables needs tenants to itself for a moment, and while it waits
-- every read of tenants waits behind it. It gives up instead: run it again.
SET LOCAL lock_timeout = '2s';
-- Nobody asks while the undo looks: a request made after its count was dropped
-- with the table.
LOCK TABLE public.deletion_requests IN ACCESS EXCLUSIVE MODE;
DO $u$
DECLARE f record; v_src text; v_n int;
BEGIN
  SELECT count(*) INTO v_n FROM public.deletion_requests WHERE state <> 'TAKEN_BACK';
  IF v_n > 0 THEN RAISE EXCEPTION 'undo of 20270308: % request(s) not taken back; nothing changed', v_n; END IF;
  IF EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_cron') THEN
    PERFORM cron.unschedule(jobid) FROM cron.job WHERE jobname IN ('deletion-housekeeping', 'deletion-mails');
  END IF;
  FOR f IN SELECT p.oid::regprocedure AS sig FROM pg_proc p WHERE p.pronamespace = 'public'::regnamespace
              AND (p.proname LIKE 'deletion\_%' OR p.proname LIKE '\_deletion\_%'
                   OR p.proname IN ('request_deletion', 'my_deletion_state', 'take_back_deletion')) LOOP
    EXECUTE format('DROP FUNCTION %s', f.sig);
  END LOOP;
  SELECT prosrc INTO v_src FROM pg_proc WHERE proname = 'shop_backup_excluded' AND pronamespace = 'public'::regnamespace;
  EXECUTE format($f$CREATE OR REPLACE FUNCTION public.shop_backup_excluded()
RETURNS text[] LANGUAGE sql IMMUTABLE AS %L$f$, replace(v_src, ', ''deletion_requests''', ''));
END $u$;
DROP TABLE public.deletion_mails, public.deletion_codes, public.deletion_requests;
NOTIFY pgrst, 'reload schema';
COMMIT;
