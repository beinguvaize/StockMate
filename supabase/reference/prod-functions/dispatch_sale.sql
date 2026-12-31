CREATE OR REPLACE FUNCTION public.dispatch_sale(p_sale_id text, p_user_id uuid DEFAULT NULL::uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- dispatch_costs_the_bill (20270192)
DECLARE
  v_sale           RECORD;
  item             RECORD;
  v_source_location UUID;
  v_remaining      NUMERIC;
  v_batch          RECORD;
  v_take           NUMERIC;
  v_total_cogs     NUMERIC := 0;
BEGIN
  SELECT * INTO v_sale FROM public.sales WHERE id = p_sale_id LIMIT 1;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Sale not found: %', p_sale_id;
  END IF;

  -- Only someone in the sale's shop (or a global admin) moves its stock.
  -- IS DISTINCT FROM: a caller with no shop (NULL) is refused too.
  IF NOT COALESCE(v_sale.tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Access denied' USING ERRCODE = '42501';
  END IF;

  -- The bill row is locked, then read again: two dispatches at once take
  -- turns, and the second sees DISPATCHED.
  -- client_lock_order (20270237): the bill's client first, then the bill row,
  -- the order edit_sale and the replay use (no lock inversion).
  IF NOT public._lock_sale_client(p_sale_id, v_sale.tenant_id) THEN NULL; END IF;
  SELECT * INTO v_sale FROM public.sales
   WHERE id = p_sale_id AND tenant_id = v_sale.tenant_id
   FOR UPDATE;

  -- A resend of a dispatch that went through: nothing left to do.
  IF v_sale.fulfillment_status = 'DISPATCHED' THEN
    RETURN;
  END IF;

  IF v_sale.voided_at IS NOT NULL OR v_sale.deleted_at IS NOT NULL THEN
    RAISE EXCEPTION USING
      MESSAGE = 'This bill is voided, so it cannot be dispatched.',
      HINT    = 'BILL_IS_VOIDED', ERRCODE = '23514';
  END IF;

  IF v_sale.fulfillment_status IS DISTINCT FROM 'PENDING_DISPATCH' THEN
    RAISE EXCEPTION 'Sale % is not pending dispatch (status: %)', p_sale_id, v_sale.fulfillment_status;
  END IF;

  -- The place the bill was saved against (process_sale stores it); the
  -- oldest warehouse only for a bill saved without one, as before.
  v_source_location := v_sale.location_id;
  IF v_source_location IS NULL THEN
    SELECT id INTO v_source_location
    FROM public.inventory_locations
    WHERE tenant_id = v_sale.tenant_id AND type = 'WAREHOUSE'
    ORDER BY created_at ASC NULLS LAST LIMIT 1;
  END IF;

  -- dispatch_blocks_negative_stock (20270195): "Stop sale on negative
  -- stock" -- process_sale's check, copied line for line, made here
  -- because process_sale skips it for a delivery bill. Against the place
  -- the goods leave from, before anything is written.
  IF COALESCE((SELECT bp.block_negative_stock FROM public.business_profile bp
                WHERE bp.tenant_id = v_sale.tenant_id LIMIT 1), FALSE) THEN
    FOR item IN
      SELECT x.name AS nm, x.quantity AS want, COALESCE(b.quantity, 0) AS have
      FROM jsonb_to_recordset(v_sale.items) AS x(id TEXT, quantity NUMERIC, name TEXT)
      JOIN public.products p ON p.id = x.id AND p.tenant_id = v_sale.tenant_id
      LEFT JOIN public.inventory_balances b
        ON b.product_id = x.id AND b.tenant_id = v_sale.tenant_id
       AND b.location_id = v_source_location
      WHERE COALESCE(p.product_type, 'GOODS') <> 'SERVICE'
        AND COALESCE(b.quantity, 0) < x.quantity
      ORDER BY x.name LIMIT 1
    LOOP
      RAISE EXCEPTION 'NEGATIVE_STOCK_BLOCKED: % has % in stock and this bill needs %',
        item.nm, ROUND(item.have::numeric, 2), ROUND(item.want::numeric, 2)
        USING ERRCODE = 'check_violation';
    END LOOP;
  END IF;

  -- stock_locks_in_order (20270262): take this bill's stock rows, then their products,
  -- in one order for every bill, so two bills with the same products in another order
  -- wait for each other instead of locking each other out. Nothing is counted here.
  DECLARE v_lock text;
  BEGIN
    FOR v_lock IN SELECT x.id FROM jsonb_to_recordset(v_sale.items) AS x(id TEXT)
                   WHERE x.id IS NOT NULL GROUP BY x.id ORDER BY x.id COLLATE "C" LOOP
      INSERT INTO public.inventory_balances (location_id, product_id, quantity, tenant_id)
      VALUES (v_source_location, v_lock, 0, v_sale.tenant_id) ON CONFLICT DO NOTHING;
      PERFORM 1 FROM public.inventory_balances WHERE location_id = v_source_location AND product_id = v_lock FOR UPDATE;
      PERFORM 1 FROM public.products WHERE id = v_lock FOR NO KEY UPDATE;
    END LOOP;
  END;
  FOR item IN SELECT * FROM jsonb_to_recordset(v_sale.items) AS x(id TEXT, quantity NUMERIC, name TEXT) LOOP
    INSERT INTO public.inventory_balances (location_id, product_id, quantity, tenant_id)
    VALUES (v_source_location, item.id, 0, v_sale.tenant_id)
    ON CONFLICT DO NOTHING;

    UPDATE public.inventory_balances
    SET quantity = GREATEST(0, quantity - item.quantity), updated_at = NOW()
    WHERE location_id = v_source_location AND product_id = item.id AND tenant_id = v_sale.tenant_id;
      -- first_sales_at_once (20270261): no row of this shop was updated though the
      -- place has one for this product: refuse, never save a bill that takes no stock.
      IF NOT FOUND AND EXISTS (SELECT 1 FROM public.inventory_balances
           WHERE location_id = v_source_location AND product_id = item.id) THEN
        RAISE EXCEPTION 'The stock record of % at this place is filed under another shop, so the bill was not saved.', COALESCE(item.name, item.id)
          USING HINT = 'STOCK_ROW_OF_ANOTHER_SHOP';
      END IF;

    -- products.stock is derived from inventory_balances by trg_sync_product_stock; a second writer here double-counted the movement.

    INSERT INTO public.movement_log (id, date, product_id, product_name, type, quantity, reason, user_id, tenant_id)
    VALUES (
      gen_random_uuid()::text, to_char(NOW(),'YYYY-MM-DD'), item.id, item.name,
      'OUT', item.quantity, 'Dispatched: ' || p_sale_id, p_user_id, v_sale.tenant_id
    );

    -- The cost rule of process_sale, copied line for line (20270192): open
    -- batches, earliest expiry first, then oldest received; the product's
    -- cost price for the units no batch covers. Keep the two in step.
    v_remaining := item.quantity;
    FOR v_batch IN SELECT id, qty_remaining, unit_cost FROM public.product_batches
      WHERE tenant_id = v_sale.tenant_id AND product_id = item.id
        AND deleted_at IS NULL AND qty_remaining > 0
      ORDER BY expiry_date ASC NULLS LAST, received_date ASC NULLS LAST, created_at ASC
    LOOP
      EXIT WHEN v_remaining <= 0;
      v_take := LEAST(v_batch.qty_remaining, v_remaining);
      v_total_cogs := v_total_cogs + v_take * COALESCE(v_batch.unit_cost, 0);
      INSERT INTO public.sale_batch_consumption (id, tenant_id, sale_id, product_id, batch_id, qty_taken, unit_cost)
      VALUES (gen_random_uuid(), v_sale.tenant_id, p_sale_id, item.id, v_batch.id, v_take, v_batch.unit_cost);
      UPDATE public.product_batches SET qty_remaining = qty_remaining - v_take, updated_at = NOW()
        WHERE id = v_batch.id;
      v_remaining := v_remaining - v_take;
    END LOOP;

    IF v_remaining > 0 THEN
      v_total_cogs := v_total_cogs + v_remaining *
        COALESCE((SELECT "costPrice" FROM public.products
                  WHERE id = item.id AND tenant_id = v_sale.tenant_id), 0);
    END IF;
  END LOOP;

  -- One write: trg_gl_sales reposts the sale journal with its cost lines.
  UPDATE public.sales
     SET fulfillment_status = 'DISPATCHED',
         "totalCogs"        = v_total_cogs
   WHERE id = p_sale_id AND tenant_id = v_sale.tenant_id;
END;
$function$
