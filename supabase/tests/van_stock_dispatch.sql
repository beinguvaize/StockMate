-- Van stock: load N, dispatch, sell M, unload the rest.
-- warehouse + van + sold must equal the start, and the van must hold N (not 2N)
-- once dispatched.
--
-- DEV ONLY. Everything is created inside one DO block that always ends in
-- RAISE EXCEPTION, so the whole transaction rolls back and nothing is kept.
-- Read the verdict from the error text: "PASS ..." or "FAIL ...".
-- A second case starts the warehouse with exactly N, where the old dispatch's
-- second deduction is clamped at zero by adjust_inventory_atomic and so mints
-- N units on the van out of nothing.
DO $t$
DECLARE
  t   uuid := gen_random_uuid();
  u   uuid := gen_random_uuid();
  wh  uuid := gen_random_uuid();
  vl  uuid := gen_random_uuid();
  veh text := 'TEST-VEH-' || substr(md5(random()::text), 1, 6);
  n   numeric := 10;
  m   numeric := 3;
  starts numeric[] := ARRAY[100, 10];
  s0  numeric;
  pid text;
  r   text;
  w1 numeric; v1 numeric; w2 numeric; v2 numeric; snap numeric;
  w3 numeric; v3 numeric; w4 numeric; v4 numeric;
  ok  boolean := true;
  out text := '';
BEGIN
  INSERT INTO public.tenants (id, name, slug) VALUES (t, 'VAN TEST', 'van-test-' || substr(t::text, 1, 8));
  INSERT INTO public.users (id, tenant_id, roles) VALUES (u::text, t, ARRAY['ADMIN']);
  -- a cash account up front, so the sale ledger trigger does not auto-provision one
  INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance, is_default)
       VALUES (gen_random_uuid()::text, t, 'Cash', 'CASH', 0, true);
  INSERT INTO public.inventory_locations (id, tenant_id, name, type, created_at)
       VALUES (wh, t, 'WH', 'WAREHOUSE', now() - interval '1 day');
  INSERT INTO public.inventory_locations (id, tenant_id, name, type, reference_id)
       VALUES (vl, t, 'Van', 'VEHICLE', veh);

  FOREACH s0 IN ARRAY starts LOOP
    pid := 'TEST-VAN-P-' || substr(md5(random()::text), 1, 6);
    INSERT INTO public.products (id, tenant_id, name, "sellingPrice", "costPrice")
         VALUES (pid, t, 'Van test product', 10, 5);
    PERFORM public.adjust_inventory_atomic(pid, wh, s0, 'opening', 'system', t);

    -- 1. loadVan, as the web and phone do it: warehouse -N, van +N
    PERFORM public.adjust_inventory_atomic(pid, wh, -n, 'Van load to vehicle ' || veh, 'system', t);
    PERFORM public.adjust_inventory_atomic(pid, vl,  n, 'Van load from warehouse', 'system', t);
    SELECT quantity INTO w1 FROM public.inventory_balances WHERE location_id = wh AND product_id = pid;
    SELECT quantity INTO v1 FROM public.inventory_balances WHERE location_id = vl AND product_id = pid;

    -- 2. dispatch, sending the van's current stock as p_loaded_stock (what both clients send)
    r := public.dispatch_vehicle_route(veh, 'drv', 'Route', 0, '[]'::jsonb,
           jsonb_build_array(jsonb_build_object('productId', pid, 'quantity', v1)), t);
    PERFORM public.lock_van_opening_stock(veh, r, t);
    SELECT opening_qty INTO snap FROM public.van_trip_stock_log WHERE route_id = r AND product_id = pid;
    SELECT quantity INTO w2 FROM public.inventory_balances WHERE location_id = wh AND product_id = pid;
    SELECT quantity INTO v2 FROM public.inventory_balances WHERE location_id = vl AND product_id = pid;

    -- 3. sell M from the van
    PERFORM public.process_sale('TEST-SALE-' || substr(md5(random()::text), 1, 8), NULL,
       jsonb_build_array(jsonb_build_object('id', pid, 'name', 'Van test product', 'quantity', m, 'price', 10, 'sellingPrice', 10)),
       m * 10, 'CASH', 'PAID', current_date::text, u, vl, r, t);
    SELECT quantity INTO w3 FROM public.inventory_balances WHERE location_id = wh AND product_id = pid;
    SELECT quantity INTO v3 FROM public.inventory_balances WHERE location_id = vl AND product_id = pid;

    -- 4. end the trip, returning what is physically left on the van (N - M)
    PERFORM public.reconcile_vehicle_route(r, 0,
       jsonb_build_array(jsonb_build_object('productId', pid, 'quantity', n - m)), 0, t);
    SELECT quantity INTO w4 FROM public.inventory_balances WHERE location_id = wh AND product_id = pid;
    SELECT quantity INTO v4 FROM public.inventory_balances WHERE location_id = vl AND product_id = pid;

    IF NOT (v2 = n AND w2 = s0 - n AND snap = n AND w4 + v4 + m = s0 AND v4 = 0) THEN ok := false; END IF;
    out := out || format(' [start=%s N=%s M=%s | load wh=%s van=%s | dispatch wh=%s van=%s snapshot=%s | sale wh=%s van=%s | unload wh=%s van=%s | wh+van+sold=%s]',
                         s0, n, m, w1, v1, w2, v2, snap, w3, v3, w4, v4, w4 + v4 + m);
  END LOOP;

  RAISE EXCEPTION '% %', CASE WHEN ok THEN 'PASS' ELSE 'FAIL' END, out;
END $t$;

-- ── Production check (read-only, aggregates only; NOT run by this branch) ──
-- Per shop: how many units the old dispatch moved onto vans a second time,
-- and what the vans hold now. units_moved_again > 0 means van stock (and the
-- warehouse) are off by up to that much, unless the extra was later unloaded.
--
-- WITH again AS (
--   SELECT tenant_id,
--          COUNT(DISTINCT substring(notes FROM 'Route: (.*)$')) AS routes,
--          SUM(qty_delta)                                       AS units_moved_again
--     FROM public.vehicle_stock_movements
--    WHERE notes LIKE 'Loaded on vehicle: % / Route: %'
--    GROUP BY tenant_id
-- ), on_vans AS (
--   SELECT il.tenant_id, SUM(ib.quantity) AS units_on_vans_now
--     FROM public.inventory_balances ib
--     JOIN public.inventory_locations il ON il.id = ib.location_id
--    WHERE il.type = 'VEHICLE' AND ib.deleted_at IS NULL
--    GROUP BY il.tenant_id
-- )
-- SELECT a.tenant_id, a.routes, a.units_moved_again, COALESCE(v.units_on_vans_now, 0) AS units_on_vans_now
--   FROM again a LEFT JOIN on_vans v USING (tenant_id)
--  ORDER BY a.units_moved_again DESC;
