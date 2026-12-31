-- Undo of 20270305_catalog_lookup.sql. Not a test. Drops the kept answers and counts;
-- no shop table is touched. Take the edge function catalog-lookup down first.
BEGIN;
DROP FUNCTION IF EXISTS public.catalog_lookup_begin(text, uuid);
DROP FUNCTION IF EXISTS public.catalog_lookup_finish(text, text, jsonb, text);
DROP TABLE IF EXISTS public.catalog_lookup_usage, public.catalog_fetches, public.catalog_items;
DO $p$
DECLARE v_src text;
BEGIN
  SELECT prosrc INTO v_src FROM pg_proc WHERE proname = 'shop_backup_excluded' AND pronamespace = 'public'::regnamespace;
  IF position(', ''catalog_lookup_usage''' IN v_src) > 0 THEN
    EXECUTE format($f$CREATE OR REPLACE FUNCTION public.shop_backup_excluded()
RETURNS text[] LANGUAGE sql IMMUTABLE AS %L$f$, replace(v_src, ', ''catalog_lookup_usage''', ''));
  END IF;
END $p$;
COMMIT;
