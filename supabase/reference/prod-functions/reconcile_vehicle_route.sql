CREATE OR REPLACE FUNCTION public.reconcile_vehicle_route(p_route_id text, p_final_odometer numeric DEFAULT 0, p_returned_stock jsonb DEFAULT '[]'::jsonb, p_actual_cash numeric DEFAULT 0, p_tenant_id uuid DEFAULT NULL::uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_tenant_id      UUID;
  v_vehicle_id     TEXT;
  v_vehicle_loc_id UUID;
  v_warehouse_loc  UUID;
  v_driver_id      TEXT;
  item             RECORD;
  v_status         TEXT;   -- 20270218
  v_bad            TEXT;   -- 20270218
BEGIN
  IF NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Access denied';
  END IF;

  v_tenant_id := p_tenant_id;

  SELECT "vehicleId", "driverId"
    INTO v_vehicle_id, v_driver_id
    FROM public.routes
   WHERE id = p_route_id AND tenant_id = v_tenant_id;

  IF v_vehicle_id IS NULL THEN
    RAISE EXCEPTION 'Route % not found.', p_route_id   -- 20270221: no tenant id in the message
      USING ERRCODE = 'P0001';
  END IF;

  -- 20270218: a trip is ended once. The row lock makes a second, concurrent
  -- call wait and then see RECONCILED.
  SELECT status INTO v_status FROM public.routes
   WHERE id = p_route_id AND tenant_id = v_tenant_id
   FOR UPDATE;
  IF upper(btrim(COALESCE(v_status, ''))) = 'RECONCILED' THEN
    RAISE EXCEPTION 'This trip is already ended (route %). It cannot be ended again.', p_route_id
      USING ERRCODE = 'P0001';
  END IF;
  -- 20270221: a cancelled trip is not ended.
  IF upper(btrim(COALESCE(v_status, ''))) IN ('CANCELLED', 'CANCELED') THEN
    RAISE EXCEPTION 'This trip was cancelled (route %). A cancelled trip cannot be ended.', p_route_id
      USING ERRCODE = 'P0001';
  END IF;

  UPDATE public.routes
     SET status          = 'RECONCILED',
         final_odometer  = p_final_odometer::TEXT,
         actual_cash     = p_actual_cash,
         reconciled_at   = NOW()::TEXT
   WHERE id = p_route_id AND tenant_id = v_tenant_id;

  SELECT id INTO v_vehicle_loc_id
    FROM public.inventory_locations
   WHERE tenant_id = v_tenant_id
     AND type = 'VEHICLE'
     AND reference_id = v_vehicle_id
   LIMIT 1;

  SELECT id INTO v_warehouse_loc
    FROM public.inventory_locations
   WHERE tenant_id = v_tenant_id
     AND type = 'WAREHOUSE'
   ORDER BY created_at ASC NULLS LAST
   LIMIT 1;

  -- 20270221: every returned line names its item.
  IF EXISTS (SELECT 1
               FROM jsonb_to_recordset(COALESCE(p_returned_stock, '[]'::jsonb)) AS s("productId" TEXT, quantity NUMERIC)
              WHERE NULLIF(btrim(s."productId"), '') IS NULL) THEN
    RAISE EXCEPTION 'A returned line has no item. Pick the item for every line before ending the trip.'
      USING ERRCODE = 'P0001';
  END IF;

  -- 20270218: a return cannot be more than the van holds for that item.
  IF v_vehicle_loc_id IS NOT NULL
     AND v_warehouse_loc IS NOT NULL
     AND jsonb_array_length(p_returned_stock) > 0
  THEN
    SELECT string_agg(format('%s (returning %s, the van has %s)',
                             COALESCE(p.name, x.pid), x.q, COALESCE(b.quantity, 0)), '; ' ORDER BY x.pid)
      INTO v_bad
      FROM (SELECT s."productId" AS pid, sum(s.quantity) AS q
              FROM jsonb_to_recordset(p_returned_stock) AS s("productId" TEXT, quantity NUMERIC)
             WHERE s.quantity > 0
             GROUP BY s."productId") x
      LEFT JOIN public.inventory_balances b
             ON b.product_id = x.pid AND b.location_id = v_vehicle_loc_id AND b.deleted_at IS NULL
      LEFT JOIN public.products p
             ON p.id = x.pid AND p.tenant_id = v_tenant_id
     WHERE x.q > COALESCE(b.quantity, 0);
    IF v_bad IS NOT NULL THEN
      RAISE EXCEPTION 'More is being returned than the van holds: %', v_bad
        USING ERRCODE = 'P0001';
    END IF;

    -- stock_rows_in_one_order (20270265): the van's and the warehouse's row of every item that
    -- comes back, then the item, in one order for every trip and bill. Nothing is counted here.
    DECLARE v_lock text;
    BEGIN
      FOR v_lock IN SELECT s."productId" FROM jsonb_to_recordset(p_returned_stock) AS s("productId" TEXT, quantity NUMERIC)
                     WHERE s.quantity > 0 GROUP BY 1 ORDER BY s."productId" COLLATE "C" LOOP
        PERFORM 1 FROM public.inventory_balances
          WHERE product_id = v_lock AND location_id IN (v_vehicle_loc_id, v_warehouse_loc)
          ORDER BY location_id FOR UPDATE;
        INSERT INTO public.inventory_balances (location_id, product_id, quantity, tenant_id)
        VALUES (v_warehouse_loc, v_lock, 0, v_tenant_id) ON CONFLICT DO NOTHING;
        PERFORM 1 FROM public.products WHERE id = v_lock FOR NO KEY UPDATE;
      END LOOP;
    END;
  END IF;

  IF v_vehicle_loc_id IS NOT NULL
     AND v_warehouse_loc IS NOT NULL
     AND jsonb_array_length(p_returned_stock) > 0
  THEN
    FOR item IN
      SELECT * FROM jsonb_to_recordset(p_returned_stock)
        AS x("productId" TEXT, quantity NUMERIC)
    LOOP
      CONTINUE WHEN item.quantity IS NULL OR item.quantity <= 0;

      PERFORM public.adjust_inventory_atomic(
        item."productId",
        v_vehicle_loc_id,
        -item.quantity,
        'Return from vehicle: ' || v_vehicle_id || ' / Route: ' || p_route_id,
        COALESCE(v_driver_id, 'system'),
        v_tenant_id
      );

      PERFORM public.adjust_inventory_atomic(
        item."productId",
        v_warehouse_loc,
        item.quantity,
        'Route reconcile return / Route: ' || p_route_id,
        COALESCE(v_driver_id, 'system'),
        v_tenant_id
      );
    END LOOP;
  END IF;
END;
$function$
