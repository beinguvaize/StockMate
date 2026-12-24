CREATE OR REPLACE FUNCTION public.gl_post_sales()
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
    PERFORM public.gl_drop_source_journal(OLD.tenant_id, 'SALE', OLD.id::text);
    RETURN OLD;
  END IF;
  IF TG_OP = 'UPDATE'
     AND NEW."totalAmount" IS NOT DISTINCT FROM OLD."totalAmount"
     AND NEW."totalCogs"   IS NOT DISTINCT FROM OLD."totalCogs"
     AND NEW.date          IS NOT DISTINCT FROM OLD.date
     AND NEW.items::text   IS NOT DISTINCT FROM OLD.items::text
     AND (NEW.deleted_at IS NULL) = (OLD.deleted_at IS NULL)
     AND (NEW.voided_at  IS NULL) = (OLD.voided_at  IS NULL)
     AND upper(COALESCE(NEW.status, '')) IS NOT DISTINCT FROM upper(COALESCE(OLD.status, ''))
     AND (upper(COALESCE(NEW."paymentStatus", '')) IN ('VOIDED','VOID','CANCELLED','FAILED','REFUNDED'))
       = (upper(COALESCE(OLD."paymentStatus", '')) IN ('VOIDED','VOID','CANCELLED','FAILED','REFUNDED'))
  THEN
    RETURN NEW;
  END IF;
  PERFORM public.gl_post_sale_row(NEW);
  RETURN NEW;
END
$function$
