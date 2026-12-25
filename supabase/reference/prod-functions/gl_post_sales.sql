CREATE OR REPLACE FUNCTION public.gl_post_sales()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_ret public.sales_returns;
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

  -- 20270167: the bill moved between counted and voided (sale_void_for_books'
  -- test), so its returns follow it out of, or back into, the books.
  IF TG_OP = 'UPDATE'
     AND (OLD.voided_at IS NOT NULL
          OR upper(COALESCE(OLD.status, ''))          IN ('VOIDED','VOID','CANCELLED','FAILED','REFUNDED')
          OR upper(COALESCE(OLD."paymentStatus", '')) IN ('VOIDED','VOID','CANCELLED','FAILED','REFUNDED'))
     IS DISTINCT FROM
         (NEW.voided_at IS NOT NULL
          OR upper(COALESCE(NEW.status, ''))          IN ('VOIDED','VOID','CANCELLED','FAILED','REFUNDED')
          OR upper(COALESCE(NEW."paymentStatus", '')) IN ('VOIDED','VOID','CANCELLED','FAILED','REFUNDED'))
  THEN
    FOR v_ret IN SELECT * FROM public.sales_returns
                  WHERE tenant_id = NEW.tenant_id AND sale_id = NEW.id ORDER BY id LOOP
      PERFORM public.gl_post_sales_return_row(v_ret);
    END LOOP;
  END IF;
  RETURN NEW;
END
$function$
