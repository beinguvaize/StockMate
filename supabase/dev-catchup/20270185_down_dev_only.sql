-- DEV ONLY (tiywdsbaymrnqmlkxupj). Undoes 20270185_till_shifts_keys_status so
-- the edited migration can be applied again. Never run on production
-- (20270185 has never been there). Refuses if any till shift or key row exists.
DO $d$
DECLARE v_src text;
BEGIN
  IF EXISTS (SELECT 1 FROM public.till_shift_sessions) OR EXISTS (SELECT 1 FROM public._till_key_escrow)
     OR EXISTS (SELECT 1 FROM public._till_key_escrow_log) THEN
    RAISE EXCEPTION 'rows exist: not dropping';
  END IF;
  DROP FUNCTION IF EXISTS public.till_status(uuid);
  DROP FUNCTION IF EXISTS public.till_key_log_list();
  DROP FUNCTION IF EXISTS public.till_key_revoke(uuid, integer);
  DROP FUNCTION IF EXISTS public.till_key_fetch(uuid);
  DROP FUNCTION IF EXISTS public.till_key_deposit(uuid, text, text);
  DROP FUNCTION IF EXISTS public.till_key_deposit(uuid, text, integer, text);
  DROP FUNCTION IF EXISTS public._till_key_log(uuid, uuid, text, integer, text);
  DROP FUNCTION IF EXISTS public.till_register(uuid, text);
  DROP FUNCTION IF EXISTS public.till_shift_close(jsonb);
  DROP FUNCTION IF EXISTS public.till_shift_open(jsonb);
  DROP FUNCTION IF EXISTS public._till_shift_expected(uuid, uuid, numeric);
  DROP FUNCTION IF EXISTS public._till_amounts(jsonb);
  DROP TABLE IF EXISTS public._till_key_escrow_log;
  DROP TABLE IF EXISTS public._till_key_escrow;
  DROP TABLE IF EXISTS public.till_shift_sessions;
  SELECT prosrc INTO v_src FROM pg_proc WHERE proname = 'shop_backup_excluded' AND pronamespace = 'public'::regnamespace;
  IF position(', ''till_shift_sessions''' in v_src) > 0 THEN
    EXECUTE format($f$CREATE OR REPLACE FUNCTION public.shop_backup_excluded()
RETURNS text[] LANGUAGE sql IMMUTABLE AS %L$f$, replace(v_src, ', ''till_shift_sessions''', ''));
  END IF;
  DELETE FROM supabase_migrations.schema_migrations WHERE version = '20270185';
END
$d$;
NOTIFY pgrst, 'reload schema';
