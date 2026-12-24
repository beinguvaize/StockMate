CREATE OR REPLACE FUNCTION public.restore_fifo(p_tenant_id uuid, p_sale_id text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE r RECORD; affected_products text[]; pid text;
BEGIN
  SELECT ARRAY_AGG(DISTINCT product_id) INTO affected_products
  FROM public.sale_batch_consumption
  WHERE tenant_id = p_tenant_id AND sale_id = p_sale_id;
  FOR r IN SELECT batch_id, qty_taken FROM public.sale_batch_consumption
           WHERE tenant_id = p_tenant_id AND sale_id = p_sale_id LOOP
    UPDATE public.product_batches SET qty_remaining = qty_remaining + r.qty_taken WHERE id = r.batch_id;
  END LOOP;
  DELETE FROM public.sale_batch_consumption WHERE tenant_id = p_tenant_id AND sale_id = p_sale_id;
  IF affected_products IS NOT NULL THEN
    FOREACH pid IN ARRAY affected_products LOOP
      PERFORM public.recompute_product_cost(p_tenant_id, pid);
    END LOOP;
  END IF;
END;
$function$
