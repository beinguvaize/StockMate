CREATE OR REPLACE FUNCTION public.tg_product_batches_classify()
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

  IF NEW.origin IS NULL THEN
    NEW.origin := CASE
      WHEN NEW.purchase_id IS NOT NULL          THEN 'PURCHASE'
      WHEN COALESCE(NEW.note,'') = 'Manufactured' THEN 'PRODUCTION'
      ELSE 'ADJUSTMENT'
    END;
  END IF;

  IF NEW.cost_basis IS NULL THEN
    NEW.cost_basis := CASE
      WHEN NEW.origin = 'PURCHASE'   THEN 'SUPPLIER_BILL'
      WHEN NEW.origin = 'PRODUCTION' THEN 'DERIVED'
      ELSE 'ESTIMATED'
    END;
  END IF;

  RETURN NEW;
END;
$function$
