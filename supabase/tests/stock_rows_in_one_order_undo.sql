-- Undo 20270265: the four parts back as they were, exactly. Undo this one before 20270262.
-- THE ONE ORDER to undo the set of 20270262, 20270265, 20270272 and 20270274:
--   1. same_document_waits_undo.sql        (20270274 and 20270272 together)
--   2. stock_rows_in_one_order_undo.sql    (20270265)
--   3. first_stock_at_once_undo.sql        (20270262)
-- Refuses while 20270272 or 20270274 is in.
SET LOCAL lock_timeout = '10s';

DO $patch$
DECLARE
  -- edit_sale's cost part: from the units still to cost, to the bill's cost
  c_cost constant text := 'v_remaining := item\.quantity;.*"totalCogs"\s*= v_total_cogs';
  r      record;
  v_oid  oid;
  v_n    int;
  v_src  text;
  v_now  text;
  v_meta text;
BEGIN
  IF EXISTS (SELECT 1 FROM pg_proc WHERE pronamespace = 'public'::regnamespace
              AND (position('same_document_waits (20270274)' IN prosrc) > 0
                OR position('stock_rows_in_one_order (20270272)' IN prosrc) > 0)) THEN
    RAISE EXCEPTION '20270274 or 20270272 is still in: undo them first, in the order at the top of this file; nothing changed';
  END IF;
  FOR r IN SELECT * FROM (VALUES
    (1, 'transfer_inventory_atomic',
$was$  -- stock_rows_in_one_order (20270265): both places' rows, the lower place id first whichever
  -- way the goods go, then the product: a load and an unload wait for each other, and for a
  -- sale at either place. The destination's row is made here at 0 when it has none.
  PERFORM 1 FROM public.inventory_balances
    WHERE product_id = p_product_id AND location_id IN (p_from_location_id, p_to_location_id)
    ORDER BY location_id FOR UPDATE;
  INSERT INTO public.inventory_balances (id, tenant_id, location_id, product_id, quantity)
  VALUES (gen_random_uuid(), p_tenant_id, p_to_location_id, p_product_id, 0) ON CONFLICT DO NOTHING;
  PERFORM 1 FROM public.products WHERE id = p_product_id FOR NO KEY UPDATE;

  SELECT COALESCE(quantity, 0) INTO v_available
    FROM public.inventory_balances
$was$,
$new$  SELECT COALESCE(quantity, 0) INTO v_available
    FROM public.inventory_balances
$new$),
    (2, 'reconcile_vehicle_route',
$was$    IF v_bad IS NOT NULL THEN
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
$was$,
$new$    IF v_bad IS NOT NULL THEN
      RAISE EXCEPTION 'More is being returned than the van holds: %', v_bad
        USING ERRCODE = 'P0001';
    END IF;
$new$),
    (3, 'edit_sale',
$was$  IF COALESCE(v_sale.fulfillment_status, 'FULFILLED') IN ('FULFILLED', 'DISPATCHED') THEN
    -- stock_rows_in_one_order (20270265): the rows of every product on the bill before and after
    -- the edit, then the products, in process_sale's order (20270262). Nothing is counted here.
    -- A row is made only for a product new to the bill: the old lines go back only to rows that exist.
    IF v_loc IS NOT NULL THEN
      DECLARE v_lock text; v_new boolean;
      BEGIN
        FOR v_lock, v_new IN
          SELECT z.id, bool_and(z.is_new) FROM (
            SELECT x.id, false AS is_new FROM jsonb_to_recordset(COALESCE(v_sale.items, '[]'::jsonb)) AS x(id TEXT)
            UNION ALL
            SELECT x.id, true FROM jsonb_to_recordset(p_items) AS x(id TEXT)
          ) z WHERE z.id IS NOT NULL GROUP BY z.id ORDER BY z.id COLLATE "C" LOOP
          IF v_new THEN
            INSERT INTO public.inventory_balances (location_id, product_id, quantity, tenant_id)
            SELECT v_loc, p.id, 0, v_tenant_id FROM public.products p WHERE p.id = v_lock ON CONFLICT DO NOTHING;
          END IF;
          PERFORM 1 FROM public.inventory_balances WHERE location_id = v_loc AND product_id = v_lock FOR UPDATE;
          PERFORM 1 FROM public.products WHERE id = v_lock FOR NO KEY UPDATE;
        END LOOP;
      END;
    END IF;
    FOR v_old IN SELECT * FROM jsonb_to_recordset(COALESCE(v_sale.items, '[]'::jsonb))
$was$,
$new$  IF COALESCE(v_sale.fulfillment_status, 'FULFILLED') IN ('FULFILLED', 'DISPATCHED') THEN
    FOR v_old IN SELECT * FROM jsonb_to_recordset(COALESCE(v_sale.items, '[]'::jsonb))
$new$),
    (4, 'process_sales_return',
$was$  -- stock_rows_in_one_order (20270265): the rows of every product that comes back, then the
  -- products, in process_sale's order (20270262) and before their batches. Nothing is counted here.
  IF v_location IS NOT NULL THEN
    DECLARE v_lock text;
    BEGIN
      FOR v_lock IN SELECT e.it->>'id' FROM jsonb_array_elements(p_items) AS e(it)
                     WHERE e.it->>'id' IS NOT NULL AND COALESCE((e.it->>'quantity')::NUMERIC, 0) > 0
                     GROUP BY 1 ORDER BY (e.it->>'id') COLLATE "C" LOOP
        INSERT INTO public.inventory_balances (location_id, product_id, quantity, tenant_id)
        VALUES (v_location, v_lock, 0, p_tenant_id) ON CONFLICT DO NOTHING;
        PERFORM 1 FROM public.inventory_balances WHERE location_id = v_location AND product_id = v_lock FOR UPDATE;
        PERFORM 1 FROM public.products WHERE id = v_lock FOR NO KEY UPDATE;
      END LOOP;
    END;
  END IF;

  -- WITH ORDINALITY: write_sales_return_lines numbers each item's line by
$was$,
$new$  -- WITH ORDINALITY: write_sales_return_lines numbers each item's line by
$new$)
  ) f(n, fn, was, becomes) ORDER BY n LOOP
    SELECT count(*), min(oid::bigint)::oid INTO v_n, v_oid FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = r.fn;
    IF v_n <> 1 THEN
      RAISE EXCEPTION '% has % versions here, not one; nothing changed', r.fn, v_n;
    END IF;
    SELECT prosrc, concat_ws('|', proowner, proacl, provolatile, prosecdef, proconfig, pg_get_function_arguments(oid))
      INTO v_src, v_meta FROM pg_proc WHERE oid = v_oid;
    IF position('(20270265)' IN v_src) = 0 THEN
      RAISE NOTICE '%: does not have it', r.fn;
      CONTINUE;
    END IF;
    IF length(v_src) - length(replace(v_src, r.was, '')) <> length(r.was) THEN
      RAISE EXCEPTION '% does not have the expected text exactly once; nothing changed', r.fn;
    END IF;
    EXECUTE replace(pg_get_functiondef(v_oid), r.was, r.becomes);
    SELECT prosrc INTO v_now FROM pg_proc WHERE oid = v_oid;
    IF v_now IS DISTINCT FROM replace(v_src, r.was, r.becomes) OR v_now = v_src THEN
      RAISE EXCEPTION '%: more than the one part changed', r.fn;
    END IF;
    IF md5(substring(v_now FROM c_cost)) IS DISTINCT FROM md5(substring(v_src FROM c_cost)) THEN
      RAISE EXCEPTION '%: the cost part changed', r.fn;
    END IF;
    IF (SELECT concat_ws('|', proowner, proacl, provolatile, prosecdef, proconfig, pg_get_function_arguments(oid)) FROM pg_proc WHERE oid = v_oid) IS DISTINCT FROM v_meta
       OR (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = r.fn) <> 1 THEN
      RAISE EXCEPTION '%: owner, grants, settings or signature changed', r.fn;
    END IF;
    RAISE NOTICE '%: as before', r.fn;
  END LOOP;
END
$patch$;

NOTIFY pgrst, 'reload schema';
