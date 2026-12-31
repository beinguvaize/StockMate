-- Undo 20270252_rust_check_daily. Drops the counts with the table (nothing else holds them).
SET LOCAL lock_timeout = '10s';
DROP FUNCTION IF EXISTS public.rust_check_summary(integer);
DROP FUNCTION IF EXISTS public.record_rust_check(uuid, date, uuid, boolean, integer, integer, integer, integer, integer);
DROP TABLE IF EXISTS public.rust_check_daily;
DO $u$
DECLARE v_src text;
BEGIN
  SELECT prosrc INTO v_src FROM pg_proc WHERE proname = 'shop_backup_excluded' AND pronamespace = 'public'::regnamespace;
  IF position(', ''rust_check_daily''' in v_src) = 0 THEN RAISE EXCEPTION 'rust_check_daily is not in shop_backup_excluded'; END IF;
  EXECUTE format($f$CREATE OR REPLACE FUNCTION public.shop_backup_excluded()
RETURNS text[] LANGUAGE sql IMMUTABLE AS %L$f$, replace(v_src, ', ''rust_check_daily''', ''));
END $u$;
NOTIFY pgrst, 'reload schema';
