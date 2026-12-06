-- Which device made an entry (item 2b)
-- ============================================================================
--
-- APPLIED to production on 6 Dec 2026. Prepared on branch tauri-spike; needs 20270120 first.
--
-- A nullable device_id on sales, client_payments, purchases and
-- supplier_payments, so a correction can say "Till 2" instead of
-- "<user>'s desktop".
--
-- How it is filled, without changing any function's signature: an app that
-- knows its device sends the header x-bookledger-device: <device uuid> with
-- its requests. PostgREST exposes request headers as request.headers; a
-- BEFORE INSERT trigger on each table copies the id into device_id when the
-- row does not carry one AND the id is a device registered for the row's
-- shop (_shop_devices). Anything else (no header, not a uuid, another
-- shop's device, a direct SQL insert) leaves device_id NULL: the attribution
-- is optional and never blocks a save. Rows written inside an RPC (sales by
-- process_sale, client payments by the settle functions) are filled the same
-- way, because the header belongs to the request.
--
-- Who the trigger runs as: tg_entry_device_id is SECURITY DEFINER (owner
-- postgres, search_path fixed to public). The web and the phone INSERT into
-- some of these tables directly as `authenticated`; an invoker trigger would
-- then run as that user, who may not EXECUTE request_device_id nor read
-- _shop_devices (both closed to clients on purpose: a client must not be able
-- to probe which device ids belong to which shop), and every such save would
-- fail with "permission denied". The trigger only reads the request header and
-- _shop_devices and only writes NEW.device_id, so running it as the owner
-- widens nothing. Granting EXECUTE to authenticated instead was rejected: it
-- would open request_device_id(any tenant) to every signed-in user.
--
-- Never blocks a save: any error inside the attribution (a header that is
-- not JSON, a lookup that fails) is caught, leaves device_id NULL and leaves a
-- trace as RAISE WARNING (in the Postgres log). This is the one deliberate
-- exception to "never swallow a write error": the attribution is not the
-- write, the row is.
--
-- Old builds send no header: device_id stays NULL, nothing else changes.
-- Existing rows are not touched (no data repair).
--
-- list_shop_devices(): device id, prefix, kind and label for the caller's
-- shop, so the app can name the device.
--
-- Restore: each trigger starts with the is_restoring() guard, so a restore
-- puts device_id back exactly as saved.

DO $chk$
BEGIN
  IF to_regclass('public._shop_devices') IS NULL THEN
    RAISE EXCEPTION '_shop_devices is missing: apply 20270120_device_bill_series first';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns
              WHERE table_schema = 'public' AND column_name = 'device_id'
                AND table_name IN ('sales', 'client_payments', 'purchases', 'supplier_payments')) THEN
    RAISE EXCEPTION 'a device_id column already exists: this migration has run';
  END IF;
END
$chk$;

ALTER TABLE public.sales             ADD COLUMN device_id uuid;
ALTER TABLE public.client_payments   ADD COLUMN device_id uuid;
ALTER TABLE public.purchases         ADD COLUMN device_id uuid;
ALTER TABLE public.supplier_payments ADD COLUMN device_id uuid;

-- The device this request comes from, if it is one of the shop's devices.
CREATE FUNCTION public.request_device_id(p_tenant_id uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_raw text := NULLIF(current_setting('request.headers', true), '');
  v_id  text;
BEGIN
  IF v_raw IS NULL OR p_tenant_id IS NULL THEN RETURN NULL; END IF;
  -- Never raises: request.headers that is not a JSON object means "no device".
  BEGIN
    v_id := lower(v_raw::jsonb ->> 'x-bookledger-device');
  EXCEPTION WHEN OTHERS THEN
    RETURN NULL;
  END;
  IF v_id IS NULL OR v_id !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
    RETURN NULL;
  END IF;
  RETURN (SELECT d.device_id FROM public._shop_devices d
           WHERE d.tenant_id = p_tenant_id AND d.device_id = v_id::uuid);
END
$function$;
REVOKE ALL ON FUNCTION public.request_device_id(uuid) FROM PUBLIC, anon, authenticated;

CREATE FUNCTION public.tg_entry_device_id()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
BEGIN
  IF public.is_restoring() THEN RETURN NEW; END IF;
  -- SECURITY DEFINER and never raising: see the header.
  BEGIN
    IF NEW.device_id IS NULL THEN
      NEW.device_id := public.request_device_id(NEW.tenant_id);
    ELSIF NOT EXISTS (SELECT 1 FROM public._shop_devices
                       WHERE tenant_id = NEW.tenant_id AND device_id = NEW.device_id) THEN
      -- a client that writes the column itself may only name its shop's devices
      NEW.device_id := NULL;
    END IF;
  EXCEPTION WHEN OTHERS THEN
    RAISE WARNING 'tg_entry_device_id: % % saved without a device (% %)', TG_TABLE_NAME, NEW.id, SQLSTATE, SQLERRM;
    NEW.device_id := NULL;
  END;
  RETURN NEW;
END
$function$;
REVOKE ALL ON FUNCTION public.tg_entry_device_id() FROM PUBLIC, anon, authenticated;

CREATE TRIGGER trg_sales_device_id BEFORE INSERT ON public.sales
  FOR EACH ROW EXECUTE FUNCTION public.tg_entry_device_id();
CREATE TRIGGER trg_client_payments_device_id BEFORE INSERT ON public.client_payments
  FOR EACH ROW EXECUTE FUNCTION public.tg_entry_device_id();
CREATE TRIGGER trg_purchases_device_id BEFORE INSERT ON public.purchases
  FOR EACH ROW EXECUTE FUNCTION public.tg_entry_device_id();
CREATE TRIGGER trg_supplier_payments_device_id BEFORE INSERT ON public.supplier_payments
  FOR EACH ROW EXECUTE FUNCTION public.tg_entry_device_id();

CREATE FUNCTION public.list_shop_devices()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_tenant uuid := public.current_tenant_id();
BEGIN
  IF v_tenant IS NULL OR auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Access denied' USING ERRCODE = 'insufficient_privilege';
  END IF;
  RETURN COALESCE((SELECT jsonb_agg(jsonb_build_object('device_id', device_id, 'prefix', prefix,
                                                       'kind', kind, 'label', label) ORDER BY prefix)
                     FROM public._shop_devices WHERE tenant_id = v_tenant), '[]'::jsonb);
END
$function$;
REVOKE ALL ON FUNCTION public.list_shop_devices() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.list_shop_devices() TO authenticated, service_role;

NOTIFY pgrst, 'reload schema';
