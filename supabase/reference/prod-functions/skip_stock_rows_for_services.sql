CREATE OR REPLACE FUNCTION public.skip_stock_rows_for_services()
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

  IF EXISTS (
    SELECT 1 FROM public.products
     WHERE id = NEW.product_id
       AND upper(coalesce(product_type, 'STANDARD')) = 'SERVICE'
  ) THEN
    RETURN NULL;
  END IF;
  RETURN NEW;
END;
$function$
