CREATE OR REPLACE FUNCTION public.recompute_product_cost(p_tenant_id uuid, p_product_id text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE v_cost numeric;
BEGIN
  SELECT CASE WHEN SUM(qty_remaining) > 0
              THEN SUM(qty_remaining * unit_cost) / SUM(qty_remaining)
              ELSE NULL END
    INTO v_cost
  FROM public.product_batches
  WHERE tenant_id = p_tenant_id AND product_id = p_product_id AND qty_remaining > 0;
  IF v_cost IS NOT NULL THEN
    UPDATE public.products SET "costPrice" = ROUND(v_cost, 4)
     WHERE id = p_product_id AND tenant_id = p_tenant_id;
  END IF;
END;
$function$
