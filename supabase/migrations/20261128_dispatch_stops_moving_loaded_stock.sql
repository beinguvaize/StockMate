-- dispatch_vehicle_route moved the van's stock a second time.
--
-- Both clients load a van first (web loadVan, phone LoadVanScreen: warehouse -N,
-- van +N), then dispatch sending p_loaded_stock = what is ON the van now. The
-- production body (recorded 28 Nov 2026 from pg_get_functiondef) then moved that
-- list warehouse -> van again. Proven on dev (supabase/tests/van_stock_dispatch.sql):
--
--   start 100, load 10, dispatch, sell 3, return 7:
--     dispatch wh=80 van=20 (opening snapshot 20); end wh=87 van=10 phantom
--   start 10 (warehouse holds exactly the load):
--     adjust_inventory_atomic clamps the warehouse at 0, so the second move
--     mints 10 on the van; wh+van+sold ends at 20 against a start of 10.
--
-- The fix: dispatch no longer touches stock. Loading is the load screens' job,
-- which already happened by the time dispatch is pressed. p_loaded_stock stays
-- in the signature (every client sends it, old phones included) and is ignored.
-- Same signature, return type, volatility (VOLATILE), SECURITY DEFINER, tenant
-- guard and ACL (CREATE OR REPLACE keeps the grants: postgres, authenticated,
-- service_role). Not a trigger, so the app.restoring guard does not apply.

CREATE OR REPLACE FUNCTION public.dispatch_vehicle_route(p_vehicle_id text, p_driver_id text, p_location text, p_odometer numeric DEFAULT 0, p_assigned_orders jsonb DEFAULT '[]'::jsonb, p_loaded_stock jsonb DEFAULT '[]'::jsonb, p_tenant_id uuid DEFAULT NULL::uuid, p_date text DEFAULT NULL::text, p_target_amount numeric DEFAULT 0, p_notes text DEFAULT NULL::text)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
DECLARE
  v_tenant_id       UUID;
  v_route_id        UUID;
  v_vehicle_loc_id  UUID;
  v_date            TEXT;
  v_invoice_id      TEXT;
  v_seq             INT;
  v_client_id       TEXT;
  v_client_name     TEXT;
BEGIN
  IF p_tenant_id <> public.current_tenant_id() AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Access denied';
  END IF;
  v_tenant_id := p_tenant_id;
  v_date      := COALESCE(p_date, NOW()::DATE::TEXT);

  -- The van still gets a stock location if it has none, as before.
  SELECT id INTO v_vehicle_loc_id
  FROM public.inventory_locations
  WHERE tenant_id = v_tenant_id AND type = 'VEHICLE' AND reference_id = p_vehicle_id
  LIMIT 1;

  IF v_vehicle_loc_id IS NULL THEN
    INSERT INTO public.inventory_locations (id, tenant_id, name, type, reference_id)
    VALUES (gen_random_uuid(), v_tenant_id, 'Vehicle: ' || p_vehicle_id, 'VEHICLE', p_vehicle_id)
    RETURNING id INTO v_vehicle_loc_id;
  END IF;

  INSERT INTO public.routes (
    id, tenant_id, "vehicleId", "driverId", location,
    status, date, "initialOdometer", target_amount, notes
  )
  VALUES (
    gen_random_uuid(), v_tenant_id, p_vehicle_id, p_driver_id, p_location,
    'ACTIVE', v_date, p_odometer, p_target_amount, p_notes
  )
  RETURNING id INTO v_route_id;

  -- p_loaded_stock: intentionally not moved. It is the van's stock as already
  -- loaded; moving it again counted it twice (see the header).

  IF jsonb_array_length(p_assigned_orders) > 0 THEN
    v_seq := 1;
    FOR v_invoice_id IN
      SELECT jsonb_array_elements_text(p_assigned_orders)
    LOOP
      SELECT client_id, client_name
      INTO v_client_id, v_client_name
      FROM public.invoices
      WHERE id = v_invoice_id AND tenant_id = v_tenant_id
      LIMIT 1;

      INSERT INTO public.route_stops (
        id, tenant_id, route_id, invoice_id,
        client_id, client_name, sequence, status, cash_collected
      ) VALUES (
        gen_random_uuid(), v_tenant_id, v_route_id, v_invoice_id,
        v_client_id, v_client_name, v_seq, 'PENDING', 0
      );

      UPDATE public.invoices
      SET delivery_status  = 'IN_TRANSIT',
          vehicle_route_id = v_route_id::TEXT
      WHERE id = v_invoice_id AND tenant_id = v_tenant_id;

      v_seq := v_seq + 1;
    END LOOP;
  END IF;

  RETURN v_route_id::TEXT;
END;
$function$;
