CREATE OR REPLACE FUNCTION public.consume_fifo(p_tenant_id uuid, p_sale_id text, p_product_id text, p_qty numeric)
 RETURNS numeric
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  b RECORD;
  v_remaining numeric := p_qty;
  v_take numeric;
  v_cogs numeric := 0;
  v_has_batches boolean;
  v_fallback_cost numeric;
BEGIN
  IF p_qty IS NULL OR p_qty <= 0 THEN RETURN 0; END IF;
  SELECT EXISTS (SELECT 1 FROM public.product_batches
    WHERE tenant_id = p_tenant_id AND product_id = p_product_id) INTO v_has_batches;
  IF NOT v_has_batches THEN
    SELECT COALESCE("costPrice", 0) INTO v_fallback_cost
    FROM public.products WHERE id = p_product_id AND tenant_id = p_tenant_id;
    RETURN COALESCE(v_fallback_cost, 0) * p_qty;
  END IF;
  FOR b IN
    SELECT id, qty_remaining, unit_cost FROM public.product_batches
    WHERE tenant_id = p_tenant_id AND product_id = p_product_id AND qty_remaining > 0
    ORDER BY received_date ASC, created_at ASC, id ASC
    FOR UPDATE
  LOOP
    EXIT WHEN v_remaining <= 0;
    v_take := LEAST(b.qty_remaining, v_remaining);
    UPDATE public.product_batches SET qty_remaining = qty_remaining - v_take WHERE id = b.id;
    INSERT INTO public.sale_batch_consumption
      (tenant_id, sale_id, product_id, batch_id, qty_taken, unit_cost)
    VALUES (p_tenant_id, p_sale_id, p_product_id, b.id, v_take, b.unit_cost);
    v_cogs := v_cogs + (v_take * b.unit_cost);
    v_remaining := v_remaining - v_take;
  END LOOP;
  IF v_remaining > 0 THEN
    SELECT unit_cost INTO v_fallback_cost FROM public.product_batches
    WHERE tenant_id = p_tenant_id AND product_id = p_product_id
    ORDER BY received_date DESC, created_at DESC LIMIT 1;
    v_cogs := v_cogs + (COALESCE(v_fallback_cost, 0) * v_remaining);
  END IF;
  -- The quantities this average is made of have just changed. Recompute
  -- here, under the locks already held, so products."costPrice" tracks the
  -- stock on the shelf instead of only tracking purchases.
  PERFORM public.recompute_product_cost(p_tenant_id, p_product_id);

  RETURN v_cogs;
END;
$function$
