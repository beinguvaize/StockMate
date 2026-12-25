-- ============================================================================
-- Moves, trip ends, edits and returns take the stock rows in the sale's order
-- ============================================================================
--
-- (20270264 is not used here; the next free number after this one is 20270266
-- or later: ask before taking one.)
--
-- APPLY THIS TOGETHER WITH 20270262, right after it; never 20270262 alone.
-- 20270262 makes sales and dispatches take their stock rows in the order of the
-- product id. The functions below still took them in their own order, so with
-- 20270262 alone a return and a sale of the same two products at the same instant
-- lock each other out MORE often than before. This file ends that.
--
-- The one order, for every function here and in 20270262: product by product in the
-- order of the product id; for each, its stock row (both places' rows, the lower
-- place id first, when goods move between two), then the product's own row; batches
-- only after all of these.
--
--   transfer_inventory_atomic   van load and unload, moves between stores. It took
--                               the source, the product, then the destination: a load
--                               and an unload of one product (two vans at once), or an
--                               unload and a sale, locked each other out.
--   reconcile_vehicle_route     the end of a trip: the same, for every item at once.
--   edit_sale                   the old lines, their batches, then the new lines.
--   process_sales_return        batches first, and the bill's order.
--
-- In a deadlock Postgres refuses one of the two (40P01) and writes nothing of it;
-- stock, cost and money were never wrong because of it.
--
-- Not changed: what is written. Each block only takes locks, and makes the stock row
-- the function was about to make, at 0. Quantities, movements, batches, cost,
-- totalCogs, profit, answers and refusals are the same (compared row by row in the
-- test). Same signatures, CREATE OR REPLACE: owner, grants, SECURITY DEFINER,
-- volatility and settings are checked. Each body is read from the database this runs
-- on; a part that is not there exactly once stops the whole run. Run twice, the
-- second run changes nothing. No table, trigger or row changes.
--
-- Needs 20270262 (and so 20270260, 20270261) and 20270221.
--
-- Undo: supabase/tests/stock_rows_in_one_order_undo.sql (exact, back to 20270262;
--       undo this before 20270262, and undo 20270262 right after it)
-- Test: supabase/tests/stock_rows_in_one_order_local.sh
-- ============================================================================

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
  -- the sale's own order first: these follow it
  FOR r IN SELECT proname, prosrc FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname IN ('process_sale', 'dispatch_sale') LOOP
    IF position('stock_locks_in_order (20270262)' IN r.prosrc) = 0 THEN
      RAISE EXCEPTION 'apply 20270262 first: % does not have it; nothing changed', r.proname;
    END IF;
  END LOOP;

  FOR r IN SELECT * FROM (VALUES
    (1, 'transfer_inventory_atomic',
$was$  SELECT COALESCE(quantity, 0) INTO v_available
    FROM public.inventory_balances
$was$,
$new$  -- stock_rows_in_one_order (20270265): both places' rows, the lower place id first whichever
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
$new$),
    (2, 'reconcile_vehicle_route',
$was$    IF v_bad IS NOT NULL THEN
      RAISE EXCEPTION 'More is being returned than the van holds: %', v_bad
        USING ERRCODE = 'P0001';
    END IF;
$was$,
$new$    IF v_bad IS NOT NULL THEN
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
$new$),
    (3, 'edit_sale',
$was$  IF COALESCE(v_sale.fulfillment_status, 'FULFILLED') IN ('FULFILLED', 'DISPATCHED') THEN
    FOR v_old IN SELECT * FROM jsonb_to_recordset(COALESCE(v_sale.items, '[]'::jsonb))
$was$,
$new$  IF COALESCE(v_sale.fulfillment_status, 'FULFILLED') IN ('FULFILLED', 'DISPATCHED') THEN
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
$new$),
    (4, 'process_sales_return',
$was$  -- WITH ORDINALITY: write_sales_return_lines numbers each item's line by
$was$,
$new$  -- stock_rows_in_one_order (20270265): the rows of every product that comes back, then the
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
$new$)
  ) f(n, fn, was, becomes) ORDER BY n LOOP
    SELECT count(*), min(oid::bigint)::oid INTO v_n, v_oid FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = r.fn;
    IF v_n <> 1 THEN
      RAISE EXCEPTION '% has % versions here, not one; nothing changed', r.fn, v_n;
    END IF;
    SELECT prosrc, concat_ws('|', proowner, proacl, provolatile, prosecdef, proconfig, pg_get_function_arguments(oid))
      INTO v_src, v_meta FROM pg_proc WHERE oid = v_oid;
    IF position(r.becomes IN v_src) > 0 THEN
      RAISE NOTICE '%: already has it', r.fn;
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
    RAISE NOTICE '%: one order', r.fn;
  END LOOP;
END
$patch$;

NOTIFY pgrst, 'reload schema';
