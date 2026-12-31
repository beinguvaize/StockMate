CREATE OR REPLACE FUNCTION public.sync_product_stock_sum()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
    v_product_id text;
    v_tenant_id  uuid;
BEGIN
  -- A restore puts back exactly what was saved. This trigger would
  -- re-post, re-derive or rewrite it, so it stands aside while one runs.
  IF public.is_restoring() THEN
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
  END IF;

    IF TG_OP = 'DELETE' THEN
        v_product_id := OLD.product_id;
        v_tenant_id  := OLD.tenant_id;
    ELSE
        v_product_id := NEW.product_id;
        v_tenant_id  := NEW.tenant_id;
    END IF;

    UPDATE public.products
    SET stock = COALESCE(
        (SELECT SUM(quantity)
         FROM public.inventory_balances
         WHERE product_id = v_product_id
           AND tenant_id  = v_tenant_id),
        0
    )
    WHERE id        = v_product_id
      AND tenant_id = v_tenant_id;

    RETURN NULL; -- Required for AFTER row triggers
END;
$function$
