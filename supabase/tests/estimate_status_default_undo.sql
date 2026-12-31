-- UNDO 20270242 (exact: the default as it was)
DO $undo$
BEGIN
  PERFORM set_config('lock_timeout', '10s', true);
  IF (SELECT column_default FROM information_schema.columns
       WHERE table_schema = 'public' AND table_name = 'estimates' AND column_name = 'status') IS DISTINCT FROM '''DRAFT''::text' THEN
    RAISE EXCEPTION '20270242 is not applied';
  END IF;
  ALTER TABLE public.estimates ALTER COLUMN status SET DEFAULT 'draft';
END $undo$;
