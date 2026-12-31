-- ==============================================================
-- 20270242 estimate_status_default
-- ==============================================================
-- estimates.status defaulted to 'draft' while estimates_status_check allows
-- only DRAFT, SENT, ACCEPTED, REJECTED, EXPIRED, CONVERTED (20260609 moved
-- the check to upper case and left the old default), so an insert that leaves
-- status out was refused. The default is now 'DRAFT', what the app sends. The
-- check and every row stay as they are. A restore writes the status it saved
-- and never uses the default.
-- Undo: supabase/tests/estimate_status_default_undo.sql
DO $mig$
DECLARE v_def text;
BEGIN
  PERFORM set_config('lock_timeout', '10s', true);
  SELECT pg_get_expr(ad.adbin, ad.adrelid) INTO v_def
    FROM pg_attribute a JOIN pg_attrdef ad ON ad.adrelid = a.attrelid AND ad.adnum = a.attnum
   WHERE a.attrelid = 'public.estimates'::regclass AND a.attname = 'status';
  IF v_def IS DISTINCT FROM '''draft''::text' THEN
    RAISE EXCEPTION '20270242: the default of estimates.status is %, not ''draft''; already applied, or look first', COALESCE(v_def, 'none');
  END IF;
  ALTER TABLE public.estimates ALTER COLUMN status SET DEFAULT 'DRAFT';
END $mig$;
