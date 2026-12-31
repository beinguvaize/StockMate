-- ============================================================================
-- How often the Rust core and the web agreed, per shop and day: numbers only
-- ============================================================================
--
-- NOT APPLIED. The web part is off in code (flag.js SHOP_CHECK_ON).
--
-- The web can work each bill on the sales screen out a second time in the Rust
-- core and count whether the two agree (src/lib/rustcore). This table collects
-- those counts so the platform admin can see them. It holds NO bill, amount,
-- price, product, customer or person: a shop, a day, and whole numbers.
--
-- No double count when an answer is lost: a browser makes one random id per
-- day (day_key), kept only until that day's counts are sent, and always sends
-- its TOTALS for the day. The server keeps the larger of what it has and what
-- arrives, so the same totals sent twice are the same row. Two browsers of one
-- shop have two keys, so neither hides the other; the admin list adds them up.
-- The key is new every day, so it does not follow a browser around.
--
-- Not shop data: kept out of shop backups (shop_backup_excluded, as 20270207
-- did for plan_limit_overages), so no restore ever writes it and it needs no
-- trigger. The rows go when the shop is deleted.
-- Undo: supabase/tests/rust_check_daily_undo.sql
-- ============================================================================

SET LOCAL lock_timeout = '10s';

CREATE TABLE IF NOT EXISTS public.rust_check_daily (
  tenant_id    uuid    NOT NULL REFERENCES public.tenants(id) ON DELETE CASCADE,
  day          date    NOT NULL,
  day_key      uuid    NOT NULL,
  edited       boolean NOT NULL,  -- true: a saved bill opened for editing
  same         integer NOT NULL DEFAULT 0,
  known_diff   integer NOT NULL DEFAULT 0,
  unknown_diff integer NOT NULL DEFAULT 0,
  skipped      integer NOT NULL DEFAULT 0,
  failed       integer NOT NULL DEFAULT 0,
  PRIMARY KEY (tenant_id, day, day_key, edited)
);
COMMENT ON TABLE public.rust_check_daily IS
  'Counts of bills the web and the Rust core worked out alike or not, per shop, day and browser-day. Numbers only.';

ALTER TABLE public.rust_check_daily ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS rust_check_daily_admin_read ON public.rust_check_daily;
CREATE POLICY rust_check_daily_admin_read ON public.rust_check_daily
  FOR SELECT TO authenticated USING (public.is_global_admin());
REVOKE ALL ON public.rust_check_daily FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.rust_check_daily TO authenticated;

-- true: kept. false: not taken (another shop, a day out of range, or too many
-- keys that day); the browser drops the counts either way.
CREATE OR REPLACE FUNCTION public.record_rust_check(
  p_tenant_id uuid, p_day date, p_day_key uuid, p_edited boolean,
  p_same integer, p_known_diff integer, p_unknown_diff integer, p_skipped integer, p_failed integer)
RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  v_tenant uuid := public.current_tenant_id();
  c_max    constant integer := 1000000;
BEGIN
  IF v_tenant IS NULL THEN
    RAISE EXCEPTION 'Access denied' USING ERRCODE = '42501';
  END IF;
  -- A platform admin looking into a shop is not that shop.
  IF p_tenant_id IS DISTINCT FROM v_tenant OR p_day_key IS NULL OR p_day IS NULL
     OR p_day < current_date - 31 OR p_day > current_date + 1 THEN
    RETURN false;
  END IF;
  -- One key a browser a day: 200 is far above any shop, and stops a loop.
  IF (SELECT count(*) FROM public.rust_check_daily WHERE tenant_id = v_tenant AND day = p_day) >= 200
     AND NOT EXISTS (SELECT 1 FROM public.rust_check_daily
                      WHERE tenant_id = v_tenant AND day = p_day AND day_key = p_day_key
                        AND edited = COALESCE(p_edited, false)) THEN
    RETURN false;
  END IF;

  INSERT INTO public.rust_check_daily AS d
    (tenant_id, day, day_key, edited, same, known_diff, unknown_diff, skipped, failed)
  VALUES (v_tenant, p_day, p_day_key, COALESCE(p_edited, false),
    LEAST(GREATEST(COALESCE(p_same, 0), 0), c_max),         LEAST(GREATEST(COALESCE(p_known_diff, 0), 0), c_max),
    LEAST(GREATEST(COALESCE(p_unknown_diff, 0), 0), c_max), LEAST(GREATEST(COALESCE(p_skipped, 0), 0), c_max),
    LEAST(GREATEST(COALESCE(p_failed, 0), 0), c_max))
  ON CONFLICT (tenant_id, day, day_key, edited) DO UPDATE SET
    same         = GREATEST(d.same, EXCLUDED.same),
    known_diff   = GREATEST(d.known_diff, EXCLUDED.known_diff),
    unknown_diff = GREATEST(d.unknown_diff, EXCLUDED.unknown_diff),
    skipped      = GREATEST(d.skipped, EXCLUDED.skipped),
    failed       = GREATEST(d.failed, EXCLUDED.failed);
  RETURN true;
END;
$function$;
REVOKE ALL ON FUNCTION public.record_rust_check(uuid, date, uuid, boolean, integer, integer, integer, integer, integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_rust_check(uuid, date, uuid, boolean, integer, integer, integer, integer, integer) TO authenticated;

-- One row per shop for the admin list. SECURITY INVOKER: the policy above is
-- what decides who sees rows, so anyone but a platform admin gets none.
CREATE OR REPLACE FUNCTION public.rust_check_summary(p_days integer DEFAULT 30)
RETURNS TABLE (tenant_id uuid, shop text, last_day date, days bigint,
  same bigint, known_diff bigint, unknown_diff bigint, skipped bigint, failed bigint,
  edited_same bigint, edited_diff bigint)
LANGUAGE sql STABLE
SET search_path TO 'public'
AS $function$
  SELECT c.tenant_id, max(t.name), max(c.day), count(DISTINCT c.day),
         sum(c.same), sum(c.known_diff), sum(c.unknown_diff), sum(c.skipped), sum(c.failed),
         COALESCE(sum(c.same) FILTER (WHERE c.edited), 0),
         COALESCE(sum(c.known_diff + c.unknown_diff) FILTER (WHERE c.edited), 0)
    FROM public.rust_check_daily c
    LEFT JOIN public.tenants t ON t.id = c.tenant_id
   WHERE c.day > current_date - LEAST(GREATEST(COALESCE(p_days, 30), 1), 366)
   GROUP BY c.tenant_id
   ORDER BY sum(c.unknown_diff) DESC, sum(c.failed) DESC, max(t.name)
$function$;
REVOKE ALL ON FUNCTION public.rust_check_summary(integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.rust_check_summary(integer) TO authenticated;

-- Out of shop backups (the way 20270207 did it: read the live list, add one name).
DO $p$
DECLARE
  v_src text;
  v_old text := E'\n  ]::text[]';
  v_new text := E', ''rust_check_daily''\n  ]::text[]';
BEGIN
  SELECT prosrc INTO v_src FROM pg_proc
   WHERE proname = 'shop_backup_excluded' AND pronamespace = 'public'::regnamespace;
  IF position('''rust_check_daily''' in v_src) > 0 THEN RETURN; END IF;
  IF v_src IS NULL OR (length(v_src) - length(replace(v_src, v_old, ''))) / length(v_old) <> 1 THEN
    RAISE EXCEPTION 'anchor not found exactly once in shop_backup_excluded';
  END IF;
  EXECUTE format($f$CREATE OR REPLACE FUNCTION public.shop_backup_excluded()
RETURNS text[] LANGUAGE sql IMMUTABLE AS %L$f$, replace(v_src, v_old, v_new));
END $p$;

DO $chk$
BEGIN
  IF EXISTS (SELECT 1 FROM public.shop_backup_tables() WHERE table_name = 'rust_check_daily') THEN
    RAISE EXCEPTION 'rust_check_daily must not be part of a shop backup';
  END IF;
END $chk$;

NOTIFY pgrst, 'reload schema';
