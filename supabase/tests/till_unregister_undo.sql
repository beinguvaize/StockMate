-- Undo of 20270268_till_unregister.sql. Refuses once a till was removed: its
-- mark is what keeps its bill numbers from being given out again. To switch it
-- off then, leave the migration in and
--   REVOKE EXECUTE ON FUNCTION public.till_unregister(uuid) FROM authenticated;
-- Never delete a row with kind = 'REMOVED'.
BEGIN;
DO $chk$
BEGIN
  IF EXISTS (SELECT 1 FROM public._shop_devices WHERE kind = 'REMOVED') THEN
    RAISE EXCEPTION 'a till was removed already: the mark has to stay';
  END IF;
END
$chk$;
DROP FUNCTION public.till_unregister(uuid);
DROP TRIGGER trg_till_still_in_shop ON public.till_sales;
DROP TRIGGER trg_till_still_in_shop ON public.till_shift_sessions;
DROP TRIGGER trg_till_still_in_shop ON public._till_key_escrow;
DROP FUNCTION public.tg_till_still_in_shop();
-- the two bodies of 20270121
CREATE OR REPLACE FUNCTION public.request_device_id(p_tenant_id uuid)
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

CREATE OR REPLACE FUNCTION public.tg_entry_device_id()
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
ALTER TABLE public._shop_devices
  DROP CONSTRAINT _shop_devices_removed_check,
  DROP CONSTRAINT _shop_devices_kind_check,
  ADD CONSTRAINT _shop_devices_kind_check CHECK (kind IN ('DESKTOP', 'PHONE')),
  DROP COLUMN removed_at,
  DROP COLUMN removed_by;
COMMIT;
NOTIFY pgrst, 'reload schema';
