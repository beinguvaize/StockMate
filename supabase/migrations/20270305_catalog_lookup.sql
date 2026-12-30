-- ============================================================================
-- Barcode fill, stage A: what Open Food Facts answered, and when to ask again
-- ============================================================================
--
-- Add Product sends a barcode to the edge function catalog-lookup, which asks
-- Open Food Facts (Food, Beauty, Products) and keeps the answer here, so a
-- barcode is asked for once for all shops.
--
--   catalog_items         one row per barcode and source; sources never blended
--   catalog_fetches       one row per barcode: being asked, found, unknown or
--                         failed, and when it may be asked again. It does not
--                         say which shop asked.
--   catalog_lookup_usage  how many new barcodes a shop had looked up in a day.
--                         A count only, no barcodes.
--
-- The apps have no rights on any of it: row security on, no policy, nothing
-- granted to anon or authenticated. Only the edge function (service role) calls
-- the two functions below.
--
-- catalog_lookup_usage has a tenant_id, so it is left out of shop backups here:
-- a restore would put an old day's count back. The other two have none, so
-- backup, restore and deleting a shop never see them.
--
-- No shop table changes and no trigger. Undo: supabase/tests/catalog_lookup_undo.sql
-- (to stop it without a migration, set the function's CATALOG_LOOKUP_ON to off).
-- ============================================================================

SET LOCAL lock_timeout = '10s';

CREATE TABLE public.catalog_items (
  code               text NOT NULL CHECK (code ~ '^([0-9]{8}|[0-9]{13})$'),
  source             text NOT NULL CHECK (source IN ('OFF_FOOD', 'OFF_BEAUTY', 'OFF_PRODUCTS')),
  name               text NOT NULL CHECK (btrim(name) <> '' AND length(name) <= 300),
  brand              text CHECK (length(brand) <= 120),
  pack_size          text CHECK (length(pack_size) <= 60),
  category_key       text CHECK (length(category_key) <= 30),
  source_categories  text[] NOT NULL DEFAULT '{}',
  image_source_url   text CHECK (length(image_source_url) <= 500),   -- kept, not shown
  source_url         text NOT NULL CHECK (length(source_url) <= 500),
  licence            text NOT NULL,
  source_modified_at timestamptz,
  fetched_at         timestamptz NOT NULL DEFAULT now(),
  -- HIDDEN: we took it down by hand. It is never shown or asked for again.
  status             text NOT NULL DEFAULT 'ACTIVE' CHECK (status IN ('ACTIVE', 'HIDDEN')),
  PRIMARY KEY (code, source)
);

CREATE TABLE public.catalog_fetches (
  code        text PRIMARY KEY CHECK (code ~ '^([0-9]{8}|[0-9]{13})$'),
  state       text NOT NULL CHECK (state IN ('FETCHING', 'FOUND', 'MISS', 'ERROR')),
  tried_at    timestamptz NOT NULL,
  next_try_at timestamptz,
  attempts    int NOT NULL DEFAULT 0,    -- failures in a row
  last_error  text
);
CREATE INDEX catalog_fetches_tried_at_idx ON public.catalog_fetches (tried_at);

CREATE TABLE public.catalog_lookup_usage (
  tenant_id uuid NOT NULL REFERENCES public.tenants(id) ON DELETE CASCADE,
  day       date NOT NULL,
  fetches   int  NOT NULL DEFAULT 0,
  PRIMARY KEY (tenant_id, day)
);
CREATE INDEX catalog_lookup_usage_day_idx ON public.catalog_lookup_usage (day);

ALTER TABLE public.catalog_items        ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.catalog_fetches      ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.catalog_lookup_usage ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.catalog_items, public.catalog_fetches, public.catalog_lookup_usage FROM PUBLIC, anon, authenticated;
GRANT ALL ON public.catalog_items, public.catalog_fetches, public.catalog_lookup_usage TO service_role;

-- ── may this barcode be asked for now? ─────────────────────────────────────
-- {status, item, reason}:
--   hit    item is the kept answer
--   miss   all three sites said they do not know it, less than 30 days ago, or
--          we hid it and no other site's answer is kept
--   busy   another shop is asking right now, it failed a short while ago, or
--          the sites are failing and we have stopped asking for 15 minutes
--   limit  5 new barcodes a minute or 500 a day for everyone, 100 a day a shop
--   fetch  the caller now holds the claim: ask, then catalog_lookup_finish.
--          item is an old answer (over 180 days) to fall back on, if any
-- A kept answer is served whatever the limits say, and costs nothing.
--
-- Kept answers are read without a lock. Only a barcode that needs asking takes
-- the lock, one for all shops because the limits are for all shops, and reads
-- again: of two shops scanning the same new item, one gets the claim.
CREATE FUNCTION public.catalog_lookup_begin(p_code text, p_tenant_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $fn$
DECLARE
  v_row   public.catalog_fetches%ROWTYPE;
  v_item  jsonb;
  v_now   timestamptz;
  v_day   date;
  v_stop  text;
  v_settled boolean;
BEGIN
  IF p_code IS NULL OR p_code !~ '^([0-9]{8}|[0-9]{13})$' THEN
    RAISE EXCEPTION 'catalog_lookup_begin: not an 8 or 13 digit code';
  END IF;
  IF p_tenant_id IS NULL THEN
    RAISE EXCEPTION 'catalog_lookup_begin: no shop';
  END IF;

  FOR v_pass IN 1..2 LOOP
    IF v_pass = 2 THEN
      PERFORM pg_advisory_xact_lock(hashtextextended('catalog_lookup', 0));
    END IF;
    v_now := clock_timestamp();   -- now() is from before the wait for the lock

    SELECT * INTO v_row FROM public.catalog_fetches f WHERE f.code = p_code;
    SELECT to_jsonb(i) INTO v_item FROM public.catalog_items i
     WHERE i.code = p_code AND i.status = 'ACTIVE'
     ORDER BY array_position(ARRAY['OFF_FOOD', 'OFF_BEAUTY', 'OFF_PRODUCTS'], i.source) LIMIT 1;

    IF v_item IS NULL AND EXISTS (SELECT 1 FROM public.catalog_items i WHERE i.code = p_code AND i.status = 'HIDDEN') THEN
      RETURN jsonb_build_object('status', 'miss');
    END IF;

    v_settled := CASE v_row.state
      WHEN 'FETCHING' THEN v_row.tried_at > v_now - interval '30 seconds'   -- older: whoever held it is gone
      ELSE v_row.next_try_at > v_now END;
    IF v_settled THEN   -- null when the barcode was never asked for
      IF v_item IS NOT NULL THEN
        RETURN jsonb_build_object('status', 'hit', 'item', v_item);
      ELSIF v_row.state = 'FETCHING' THEN
        RETURN jsonb_build_object('status', 'busy', 'reason', 'being_asked');
      ELSIF v_row.state = 'ERROR' THEN
        RETURN jsonb_build_object('status', 'busy', 'reason', 'failed_lately');
      END IF;
      RETURN jsonb_build_object('status', 'miss');
    END IF;
  END LOOP;

  v_day := (v_now AT TIME ZONE 'Asia/Kolkata')::date;
  v_stop := CASE
    -- the fifth failure inside 5 minutes stops all asking for 15 minutes
    WHEN EXISTS (
      SELECT 1 FROM (
        SELECT f.tried_at, lag(f.tried_at, 4) OVER (ORDER BY f.tried_at) AS fifth_back
          FROM public.catalog_fetches f
         WHERE f.state = 'ERROR' AND f.tried_at > v_now - interval '20 minutes') e
       WHERE e.tried_at > v_now - interval '15 minutes'
         AND e.fifth_back >= e.tried_at - interval '5 minutes') THEN 'sites_failing'
    WHEN (SELECT count(*) FROM public.catalog_fetches f WHERE f.tried_at > v_now - interval '1 minute') >= 5 THEN 'minute'
    WHEN (SELECT COALESCE(sum(u.fetches), 0) FROM public.catalog_lookup_usage u WHERE u.day = v_day) >= 500 THEN 'day'
    WHEN (SELECT u.fetches FROM public.catalog_lookup_usage u WHERE u.tenant_id = p_tenant_id AND u.day = v_day) >= 100 THEN 'shop_day'
  END;
  IF v_stop IS NOT NULL THEN
    IF v_item IS NOT NULL THEN
      RETURN jsonb_build_object('status', 'hit', 'item', v_item);
    END IF;
    RETURN jsonb_build_object('status', CASE v_stop WHEN 'sites_failing' THEN 'busy' ELSE 'limit' END, 'reason', v_stop);
  END IF;

  INSERT INTO public.catalog_fetches AS f (code, state, tried_at) VALUES (p_code, 'FETCHING', v_now)
  ON CONFLICT (code) DO UPDATE SET state = 'FETCHING', tried_at = v_now, next_try_at = NULL;
  INSERT INTO public.catalog_lookup_usage AS u (tenant_id, day, fetches) VALUES (p_tenant_id, v_day, 1)
  ON CONFLICT (tenant_id, day) DO UPDATE SET fetches = u.fetches + 1;
  RETURN jsonb_build_object('status', 'fetch', 'item', v_item);
END
$fn$;

-- ── what the sites answered ────────────────────────────────────────────────
-- p_outcome FOUND (p_item is the row to keep), MISS (all three said unknown) or
-- ERROR (p_error says why). An old answer stays when a refresh fails or finds
-- nothing. Answers what became of it:
--   kept    written down
--   hidden  the item found is one we hid: do not show it
--   closed  nothing was written, the claim was no longer open
CREATE FUNCTION public.catalog_lookup_finish(p_code text, p_outcome text, p_item jsonb, p_error text)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $fn$
DECLARE
  v_state  text;
  v_hidden boolean;
  v_now    timestamptz := clock_timestamp();
BEGIN
  IF p_outcome IS NULL OR p_outcome NOT IN ('FOUND', 'MISS', 'ERROR') THEN
    RAISE EXCEPTION 'catalog_lookup_finish: unknown outcome %', p_outcome;
  END IF;
  SELECT f.state INTO v_state FROM public.catalog_fetches f WHERE f.code = p_code FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'catalog_lookup_finish: % was never claimed', p_code;
  END IF;
  v_hidden := p_outcome = 'FOUND' AND EXISTS (
    SELECT 1 FROM public.catalog_items i
     WHERE i.code = p_code AND i.source = p_item->>'source' AND i.status = 'HIDDEN');
  IF v_state <> 'FETCHING' THEN
    RETURN CASE WHEN v_hidden THEN 'hidden' ELSE 'closed' END;
  END IF;

  IF p_outcome = 'FOUND' THEN
    INSERT INTO public.catalog_items AS i
      (code, source, name, brand, pack_size, category_key, source_categories,
       image_source_url, source_url, licence, source_modified_at, fetched_at)
    VALUES (p_code, p_item->>'source', p_item->>'name', p_item->>'brand', p_item->>'pack_size', p_item->>'category_key',
       ARRAY(SELECT jsonb_array_elements_text(COALESCE(NULLIF(p_item->'source_categories', 'null'::jsonb), '[]'::jsonb))),
       p_item->>'image_source_url', p_item->>'source_url', p_item->>'licence',
       (p_item->>'source_modified_at')::timestamptz, v_now)
    ON CONFLICT (code, source) DO UPDATE SET
       name = EXCLUDED.name, brand = EXCLUDED.brand, pack_size = EXCLUDED.pack_size, category_key = EXCLUDED.category_key,
       source_categories = EXCLUDED.source_categories, image_source_url = EXCLUDED.image_source_url,
       source_url = EXCLUDED.source_url, licence = EXCLUDED.licence,
       source_modified_at = EXCLUDED.source_modified_at, fetched_at = EXCLUDED.fetched_at;
  END IF;

  UPDATE public.catalog_fetches f SET
    state = p_outcome,
    attempts = CASE p_outcome WHEN 'ERROR' THEN f.attempts + 1 ELSE 0 END,
    last_error = CASE p_outcome WHEN 'ERROR' THEN left(COALESCE(p_error, 'no reason given'), 300) END,
    next_try_at = v_now + CASE
      WHEN p_outcome = 'FOUND' THEN interval '180 days'
      WHEN p_outcome = 'MISS'  THEN interval '30 days'
      WHEN f.attempts = 0      THEN interval '15 minutes'
      WHEN f.attempts = 1      THEN interval '1 hour'
      ELSE interval '6 hours' END
  WHERE f.code = p_code;
  RETURN CASE WHEN v_hidden THEN 'hidden' ELSE 'kept' END;
END
$fn$;

REVOKE ALL ON FUNCTION public.catalog_lookup_begin(text, uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.catalog_lookup_finish(text, text, jsonb, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.catalog_lookup_begin(text, uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.catalog_lookup_finish(text, text, jsonb, text) TO service_role;

-- ── keep the count out of shop backups ─────────────────────────────────────
-- Added to the end of the live body's list, so tables other migrations added stay.
DO $p$
DECLARE
  v_src text;
  v_old text := E'\n  ]::text[]';
BEGIN
  SELECT prosrc INTO v_src FROM pg_proc
   WHERE proname = 'shop_backup_excluded' AND pronamespace = 'public'::regnamespace;
  IF v_src IS NULL OR (length(v_src) - length(replace(v_src, v_old, ''))) / length(v_old) <> 1 THEN
    RAISE EXCEPTION 'anchor not found exactly once in shop_backup_excluded';
  END IF;
  EXECUTE format($f$CREATE OR REPLACE FUNCTION public.shop_backup_excluded()
RETURNS text[] LANGUAGE sql IMMUTABLE AS %L$f$, replace(v_src, v_old, ', ''catalog_lookup_usage''' || v_old));
END $p$;
