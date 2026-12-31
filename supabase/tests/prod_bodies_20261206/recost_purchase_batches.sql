
DECLARE
  v_sale_id    text;
  v_product_id text;
BEGIN
  UPDATE public.product_batches
    SET unit_cost = p_unit_cost, updated_at = NOW()
    WHERE purchase_id = p_purchase_id AND tenant_id = p_tenant_id;

  UPDATE public.sale_batch_consumption
    SET unit_cost = p_unit_cost
    WHERE tenant_id = p_tenant_id
      AND batch_id IN (SELECT id FROM public.product_batches
                       WHERE purchase_id = p_purchase_id AND tenant_id = p_tenant_id);

  FOR v_sale_id IN
    SELECT DISTINCT sale_id FROM public.sale_batch_consumption
    WHERE tenant_id = p_tenant_id
      AND batch_id IN (SELECT id FROM public.product_batches
                       WHERE purchase_id = p_purchase_id AND tenant_id = p_tenant_id)
  LOOP
    UPDATE public.sales s
      SET "totalCogs" = (SELECT COALESCE(SUM(qty_taken * unit_cost), 0)
                         FROM public.sale_batch_consumption
                         WHERE sale_id = v_sale_id AND tenant_id = p_tenant_id)
      WHERE s.id = v_sale_id AND s.tenant_id = p_tenant_id;
  END LOOP;

  -- The missing step: the product's weighted average is derived from its open
  -- batches, and one of them just changed cost.
  FOR v_product_id IN
    SELECT DISTINCT product_id FROM public.product_batches
    WHERE purchase_id = p_purchase_id AND tenant_id = p_tenant_id
  LOOP
    PERFORM public.recompute_product_cost(p_tenant_id, v_product_id);
  END LOOP;
END;
