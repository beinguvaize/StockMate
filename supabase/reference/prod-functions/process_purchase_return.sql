CREATE OR REPLACE FUNCTION public.process_purchase_return(p_id text, p_tenant_id uuid, p_purchase_id text, p_supplier_id uuid, p_supplier_name text, p_product_id text, p_product_name text, p_quantity numeric, p_unit_price numeric, p_total_amount numeric, p_reason text, p_date date, p_location_id uuid DEFAULT NULL::uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_target_location uuid := p_location_id;
  v_left            numeric := COALESCE(p_quantity, 0);
  v_available       numeric;
  v_take            numeric;
  r                 record;
BEGIN
  IF NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Access denied';
  END IF;

  -- same_document_waits (20270274): the purchase the goods came on is held first. A delete or an
  -- edit of it that was running has finished, and the next one finds this return.
  PERFORM 1 FROM public.purchases WHERE id = p_purchase_id AND tenant_id = p_tenant_id FOR NO KEY UPDATE;

  IF v_target_location IS NULL THEN
    SELECT id INTO v_target_location
    FROM public.inventory_locations
    WHERE tenant_id = p_tenant_id AND type = 'WAREHOUSE'
    ORDER BY created_at ASC NULLS LAST
    LIMIT 1;
  END IF;

  -- stock_rows_in_one_order (20270272): the item's stock row, then the item, before its batches.
  PERFORM 1 FROM public.inventory_balances WHERE location_id = v_target_location AND product_id = p_product_id FOR UPDATE;
  PERFORM 1 FROM public.products WHERE id = p_product_id FOR NO KEY UPDATE;

  -- ── Batches ───────────────────────────────────────────────────────────────
  -- Prefer the batch this very purchase created; that is the stock being sent
  -- back. Fall back to oldest-first across the product only when the return is
  -- not tied to a purchase, which matches how FIFO consumes.
  IF p_product_id IS NOT NULL AND v_left > 0 THEN
    SELECT COALESCE(SUM(qty_remaining), 0) INTO v_available
    FROM public.product_batches
    WHERE tenant_id = p_tenant_id AND product_id = p_product_id
      AND deleted_at IS NULL
      AND (p_purchase_id IS NULL OR purchase_id = p_purchase_id);

    IF v_available < v_left THEN
      RAISE EXCEPTION
        'Cannot return % of %: only % remain%s from this purchase — the rest has already been sold',
        v_left, COALESCE(p_product_name, p_product_id), v_available,
        CASE WHEN v_available = 1 THEN '' ELSE '' END;
    END IF;

    FOR r IN
      SELECT id, qty_remaining
      FROM public.product_batches
      WHERE tenant_id = p_tenant_id AND product_id = p_product_id
        AND deleted_at IS NULL AND qty_remaining > 0
        AND (p_purchase_id IS NULL OR purchase_id = p_purchase_id)
      ORDER BY received_date ASC NULLS LAST, created_at ASC
      FOR UPDATE
    LOOP
      EXIT WHEN v_left <= 0;
      v_take := LEAST(r.qty_remaining, v_left);
      UPDATE public.product_batches
         SET qty_remaining = qty_remaining - v_take, updated_at = now()
       WHERE id = r.id;
      v_left := v_left - v_take;
    END LOOP;
  END IF;

  INSERT INTO public.purchase_returns (
    id, tenant_id, purchase_id, supplier_id, supplier_name,
    product_id, product_name, quantity, unit_price, total_amount, reason, date
  ) VALUES (
    p_id, p_tenant_id, p_purchase_id, p_supplier_id, p_supplier_name,
    p_product_id, p_product_name, p_quantity, p_unit_price, p_total_amount, p_reason, p_date
  );

  -- Goods went back, so we owe the supplier that much less. Without this the
  -- credit note reduces the bill due when it is offset while the balance stays
  -- put, and the two disagree from then on.
  UPDATE public.suppliers
     SET balance = COALESCE(balance,0) - COALESCE(p_total_amount,0),
         updated_at = now()
   WHERE id = p_supplier_id::text AND tenant_id = p_tenant_id;

  IF p_product_id IS NOT NULL AND p_quantity > 0 THEN
    -- products.stock is derived from inventory_balances by trg_sync_product_stock;
    -- a second writer here would double-count the movement.
    PERFORM public.adjust_inventory_atomic(
      p_product_id, v_target_location, -p_quantity,
      'Purchase Return: ' || p_id, NULL, p_tenant_id
    );
  END IF;
END;
$function$
