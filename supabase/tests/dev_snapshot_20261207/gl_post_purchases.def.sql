CREATE OR REPLACE FUNCTION public.gl_post_purchases()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
BEGIN
  -- A restore puts back exactly what was saved. This trigger would
  -- re-post, re-derive or rewrite it, so it stands aside while one runs.
  IF public.is_restoring() THEN
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
  END IF;
  IF TG_OP = 'DELETE' THEN
    PERFORM public.gl_drop_source_journal(OLD.tenant_id, 'PURCHASE', OLD.id::text);
    RETURN OLD;
  END IF;
  IF TG_OP = 'UPDATE'
     AND NEW.total_amount IS NOT DISTINCT FROM OLD.total_amount
     AND NEW.amount_owed  IS NOT DISTINCT FROM OLD.amount_owed
     AND NEW.date         IS NOT DISTINCT FROM OLD.date
     AND NEW.payment_type IS NOT DISTINCT FROM OLD.payment_type
     AND (NEW.deleted_at IS NULL) = (OLD.deleted_at IS NULL)
  THEN
    RETURN NEW;
  END IF;
  PERFORM public.gl_post_purchase_row(NEW);
  RETURN NEW;
END
$function$
