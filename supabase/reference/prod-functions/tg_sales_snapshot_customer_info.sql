CREATE OR REPLACE FUNCTION public.tg_sales_snapshot_customer_info()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  c record;
BEGIN
  -- A restore puts back exactly what was saved. This trigger would
  -- re-post, re-derive or rewrite it, so it stands aside while one runs.
  IF public.is_restoring() THEN
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
  END IF;

  -- Only fill when caller didn't supply customer info and a client is linked.
  IF NEW."customerInfo" IS NOT NULL OR NEW."shopId" IS NULL THEN
    RETURN NEW;
  END IF;

  SELECT name, gstin, address, phone, state
    INTO c
  FROM public.clients
  WHERE id = NEW."shopId" AND tenant_id = NEW.tenant_id
  LIMIT 1;

  IF NOT FOUND THEN
    RETURN NEW;
  END IF;

  NEW."customerInfo" := jsonb_strip_nulls(jsonb_build_object(
    'id',      NEW."shopId",
    'name',    c.name,
    'gstin',   NULLIF(c.gstin, ''),
    'address', NULLIF(c.address, ''),
    'phone',   NULLIF(c.phone, ''),
    'state',   NULLIF(c.state, '')
  ));
  RETURN NEW;
END;
$function$
