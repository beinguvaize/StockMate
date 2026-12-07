-- Signed 4-day pass: the server-side backstop (item 2d)
-- ============================================================================
--
-- APPLIED to production on 6 Dec 2026. Prepared on branch tauri-spike; needs 20270120 and 20270121.
--
-- The pass itself is issued by the edge function supabase/functions/issue-pass
-- (Ed25519, key in the Edge Function secret PASS_SIGNING_KEY; not deployed).
-- This migration only records, for the owner to see, bills a device made
-- AFTER the pass it held had run out. It never refuses a bill (this version).
--
-- How the server knows: a device that holds a verified pass sends the header
-- x-bookledger-pass-expires: <the pass's expires_at, ISO 8601> with its
-- requests, next to x-bookledger-device (20270121). An AFTER INSERT trigger on
-- sales compares the bill's time, COALESCE(sold_at, created_at), with it and,
-- if the bill is later, writes one row to _pass_flags. Only registered devices
-- of the row's shop count (request_device_id); a missing or malformed header
-- flags nothing. sold_at is the device's billing time, kept by process_sale
-- only within its window (not over 10 minutes ahead, not over 60 days old).
--
-- Never blocks a save: the whole check is caught; an error (e.g. a header
-- such as 2026-13-45T10:00:00Z that has the right shape but is no date, which
-- the cast would refuse) flags nothing and leaves a RAISE WARNING in the
-- Postgres log. The bill is saved either way. SECURITY DEFINER: it runs on a
-- direct INSERT by `authenticated` too and writes _pass_flags, closed to
-- clients.
--
-- pass_flags_list(): the shop owner reads the flags. Leading underscore: not in
-- shop backups/restores. The trigger stands aside under app.restoring.
--
-- Old builds: send neither header; nothing is flagged; nothing else changes.

DO $chk$
BEGIN
  IF to_regprocedure('public.request_device_id(uuid)') IS NULL THEN
    RAISE EXCEPTION 'request_device_id is missing: apply 20270121_entry_device_id first';
  END IF;
  IF to_regclass('public._pass_flags') IS NOT NULL THEN
    RAISE EXCEPTION '_pass_flags already exists: this migration has run';
  END IF;
END
$chk$;

CREATE TABLE public._pass_flags (
  id              bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  tenant_id       uuid        NOT NULL,
  sale_id         text        NOT NULL,
  device_id       uuid        NOT NULL,
  billed_at       timestamptz NOT NULL,
  pass_expires_at timestamptz NOT NULL,
  flagged_at      timestamptz NOT NULL DEFAULT now(),
  UNIQUE (tenant_id, sale_id)
);
ALTER TABLE public._pass_flags ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public._pass_flags FROM PUBLIC, anon, authenticated;

CREATE FUNCTION public.tg_sales_pass_flag()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_raw    text;
  v_exp    text;
  v_device uuid;
  v_at     timestamptz;
BEGIN
  IF public.is_restoring() THEN RETURN NULL; END IF;
  v_raw := NULLIF(current_setting('request.headers', true), '');
  IF v_raw IS NULL THEN RETURN NULL; END IF;
  -- Never blocks the bill: see the header.
  BEGIN
    v_exp := v_raw::jsonb ->> 'x-bookledger-pass-expires';
    -- ISO 8601 with a zone, nothing else (never cast free text)
    IF v_exp IS NULL OR v_exp !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]{1,6})?(Z|[+-][0-9]{2}:[0-9]{2})$' THEN
      RETURN NULL;
    END IF;
    v_device := public.request_device_id(NEW.tenant_id);
    IF v_device IS NULL THEN RETURN NULL; END IF;
    v_at := COALESCE(NEW.sold_at, NEW.created_at, now());
    IF v_at > v_exp::timestamptz THEN
      INSERT INTO public._pass_flags (tenant_id, sale_id, device_id, billed_at, pass_expires_at)
      VALUES (NEW.tenant_id, NEW.id, v_device, v_at, v_exp::timestamptz)
      ON CONFLICT (tenant_id, sale_id) DO NOTHING;
    END IF;
  EXCEPTION WHEN OTHERS THEN
    RAISE WARNING 'tg_sales_pass_flag: bill % not checked against its pass (% %)', NEW.id, SQLSTATE, SQLERRM;
  END;
  RETURN NULL;
END
$function$;
REVOKE ALL ON FUNCTION public.tg_sales_pass_flag() FROM PUBLIC, anon, authenticated;
CREATE TRIGGER trg_sales_pass_flag AFTER INSERT ON public.sales
  FOR EACH ROW EXECUTE FUNCTION public.tg_sales_pass_flag();

CREATE FUNCTION public.pass_flags_list()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_t uuid;
BEGIN
  SELECT u.tenant_id INTO v_t FROM public.users u
   WHERE u.id = (auth.uid())::text AND u.deleted_at IS NULL AND u.roles @> ARRAY['OWNER']::text[] LIMIT 1;
  IF v_t IS NULL THEN RAISE EXCEPTION 'Access denied' USING ERRCODE = 'insufficient_privilege'; END IF;
  RETURN COALESCE((SELECT jsonb_agg(jsonb_build_object('sale_id', f.sale_id, 'device_id', f.device_id, 'prefix', d.prefix,
                                                       'label', d.label, 'billed_at', f.billed_at,
                                                       'pass_expires_at', f.pass_expires_at, 'flagged_at', f.flagged_at)
                                    ORDER BY f.id DESC)
                     FROM (SELECT * FROM public._pass_flags WHERE tenant_id = v_t ORDER BY id DESC LIMIT 500) f
                     LEFT JOIN public._shop_devices d ON d.tenant_id = f.tenant_id AND d.device_id = f.device_id), '[]'::jsonb);
END
$function$;
REVOKE ALL ON FUNCTION public.pass_flags_list() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.pass_flags_list() TO authenticated, service_role;

NOTIFY pgrst, 'reload schema';
