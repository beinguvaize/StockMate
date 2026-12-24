CREATE OR REPLACE FUNCTION public.tg_product_batches_log_movement()
 RETURNS trigger
 LANGUAGE plpgsql
AS $function$
BEGIN
  -- A restore puts back exactly what was saved. This trigger would
  -- re-post, re-derive or rewrite it, so it stands aside while one runs.
  IF public.is_restoring() THEN
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
  END IF;

  IF NEW.origin = 'PURCHASE' OR COALESCE(NEW.qty_received, 0) <= 0 THEN
    RETURN NEW;
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.movement_log m
     WHERE m.product_id = NEW.product_id
       AND m.tenant_id  = NEW.tenant_id
       AND m.xmin       = pg_current_xact_id()::text::xid
  ) THEN
    RETURN NEW;
  END IF;

  INSERT INTO public.movement_log (id, product_id, type, quantity, reason, user_id, tenant_id, date)
  VALUES (
    'LOG-' || floor(extract(epoch from now())) || '-' || substr(md5(random()::text), 1, 5),
    NEW.product_id,
    'IN',
    NEW.qty_received,
    COALESCE(NULLIF(trim(NEW.note), ''), initcap(NEW.origin) || ' stock added'),
    'system',
    NEW.tenant_id,
    COALESCE(NEW.received_date::timestamptz, now())
  );

  RETURN NEW;
END;
$function$
