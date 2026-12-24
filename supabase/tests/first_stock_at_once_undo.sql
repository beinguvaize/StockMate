-- Undo 20270262: the seven parts back as they were, exactly. Undo 20270265 before this
-- one, and this one before 20270261.
-- THE ONE ORDER to undo the set of 20270262, 20270265, 20270272 and 20270274:
--   1. same_document_waits_undo.sql        (20270274 and 20270272 together)
--   2. stock_rows_in_one_order_undo.sql    (20270265)
--   3. first_stock_at_once_undo.sql        (20270262)
-- Refuses while one of the other three is in. Undo 20270261 after it.
DO $patch$
DECLARE
  -- the cost part: from the units still to cost, to the bill's cost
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
                OR position('stock_rows_in_one_order (20270272)' IN prosrc) > 0
                OR position('stock_rows_in_one_order (20270265)' IN prosrc) > 0)) THEN
    RAISE EXCEPTION '20270274, 20270272 or 20270265 is still in: undo them first, in the order at the top of this file; nothing changed';
  END IF;
  FOR r IN SELECT * FROM (VALUES
    (1, 'adjust_inventory_atomic',
$was$    INSERT INTO public.inventory_balances (product_id, location_id, quantity, tenant_id)
    VALUES (p_product_id, v_actual_location_id, p_amount, p_tenant_id)
    ON CONFLICT (product_id, location_id)
    DO UPDATE SET
        quantity   = GREATEST(0, public.inventory_balances.quantity + EXCLUDED.quantity),
        updated_at = NOW()
    RETURNING quantity INTO v_qty_after;$was$,
$new$    BEGIN
      INSERT INTO public.inventory_balances (product_id, location_id, quantity, tenant_id)
      VALUES (p_product_id, v_actual_location_id, p_amount, p_tenant_id)
      ON CONFLICT (product_id, location_id)
      DO UPDATE SET
          quantity   = GREATEST(0, public.inventory_balances.quantity + EXCLUDED.quantity),
          updated_at = NOW()
      RETURNING quantity INTO v_qty_after;
    EXCEPTION WHEN unique_violation THEN
      -- first_stock_at_once (20270262): another sale or move made this product's first row
      -- here in the same instant and met the table's other key. The row is there now.
      INSERT INTO public.inventory_balances (product_id, location_id, quantity, tenant_id)
      VALUES (p_product_id, v_actual_location_id, p_amount, p_tenant_id)
      ON CONFLICT (product_id, location_id)
      DO UPDATE SET
          quantity   = GREATEST(0, public.inventory_balances.quantity + EXCLUDED.quantity),
          updated_at = NOW()
      RETURNING quantity INTO v_qty_after;
    END;$new$),
    (2, 'adjust_inventory_atomic',
$was$'LOG-' || floor(extract(epoch from now())) || '-' || substr(md5(random()::text), 1, 5),$was$,
$new$'LOG-' || floor(extract(epoch from now())) || '-' || gen_random_uuid()::text,$new$),
    (3, 'process_sales_return',
$was$        INSERT INTO public.inventory_balances (location_id, product_id, quantity, tenant_id)
        VALUES (v_location, v_pid, v_restored, p_tenant_id)
        ON CONFLICT (product_id, location_id)
        DO UPDATE SET quantity = public.inventory_balances.quantity + EXCLUDED.quantity,
                      updated_at = NOW();$was$,
$new$        BEGIN
          INSERT INTO public.inventory_balances (location_id, product_id, quantity, tenant_id)
          VALUES (v_location, v_pid, v_restored, p_tenant_id)
          ON CONFLICT (product_id, location_id)
          DO UPDATE SET quantity = public.inventory_balances.quantity + EXCLUDED.quantity,
                        updated_at = NOW();
        EXCEPTION WHEN unique_violation THEN
          -- first_stock_at_once (20270262): another sale or move made this product's first row
          -- here in the same instant and met the table's other key. The row is there now.
          INSERT INTO public.inventory_balances (location_id, product_id, quantity, tenant_id)
          VALUES (v_location, v_pid, v_restored, p_tenant_id)
          ON CONFLICT (product_id, location_id)
          DO UPDATE SET quantity = public.inventory_balances.quantity + EXCLUDED.quantity,
                        updated_at = NOW();
        END;$new$),
    (4, 'edit_sale',
$was$        ON CONFLICT (location_id, product_id, tenant_id) DO NOTHING;
        UPDATE public.inventory_balances
          SET quantity = GREATEST(0, quantity - item.quantity), updated_at = NOW()
          WHERE location_id = v_loc AND product_id = item.id AND tenant_id = v_tenant_id;$was$,
$new$        ON CONFLICT DO NOTHING;
        UPDATE public.inventory_balances
          SET quantity = GREATEST(0, quantity - item.quantity), updated_at = NOW()
          WHERE location_id = v_loc AND product_id = item.id AND tenant_id = v_tenant_id;
        -- first_stock_at_once (20270262): as in process_sale (20270261), never save a
        -- bill that takes no stock because the row is filed under another shop.
        IF NOT FOUND AND EXISTS (SELECT 1 FROM public.inventory_balances
             WHERE location_id = v_loc AND product_id = item.id) THEN
          RAISE EXCEPTION 'The stock record of % at this place is filed under another shop, so the bill was not saved.', COALESCE(item.name, item.id)
            USING HINT = 'STOCK_ROW_OF_ANOTHER_SHOP';
        END IF;$new$),
    (5, 'process_sale',
$was$    FOR item IN SELECT * FROM jsonb_to_recordset(p_items) AS x(id TEXT, quantity NUMERIC, name TEXT) LOOP
$was$,
$new$    -- stock_locks_in_order (20270262): take this bill's stock rows, then their products,
    -- in one order for every bill, so two bills with the same products in another order
    -- wait for each other instead of locking each other out. Nothing is counted here.
    DECLARE v_lock text;
    BEGIN
      FOR v_lock IN SELECT x.id FROM jsonb_to_recordset(p_items) AS x(id TEXT)
                     WHERE x.id IS NOT NULL GROUP BY x.id ORDER BY x.id COLLATE "C" LOOP
        INSERT INTO public.inventory_balances (location_id, product_id, quantity, tenant_id)
        VALUES (v_source_location, v_lock, 0, v_tenant_id) ON CONFLICT DO NOTHING;
        PERFORM 1 FROM public.inventory_balances WHERE location_id = v_source_location AND product_id = v_lock FOR UPDATE;
        PERFORM 1 FROM public.products WHERE id = v_lock FOR NO KEY UPDATE;
      END LOOP;
    END;
    FOR item IN SELECT * FROM jsonb_to_recordset(p_items) AS x(id TEXT, quantity NUMERIC, name TEXT) LOOP
$new$),
    (6, 'dispatch_sale',
$was$  FOR item IN SELECT * FROM jsonb_to_recordset(v_sale.items) AS x(id TEXT, quantity NUMERIC, name TEXT) LOOP
$was$,
$new$  -- stock_locks_in_order (20270262): take this bill's stock rows, then their products,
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
$new$),
    (7, 'tg_product_batches_log_movement',
$was$'LOG-' || floor(extract(epoch from now())) || '-' || substr(md5(random()::text), 1, 5),$was$,
$new$'LOG-' || floor(extract(epoch from now())) || '-' || gen_random_uuid()::text,$new$)
  ) f(n, fn, was, becomes) ORDER BY n LOOP
    SELECT count(*), min(oid::bigint)::oid INTO v_n, v_oid FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = r.fn;
    IF v_n <> 1 THEN
      RAISE EXCEPTION '% has % versions here, not one; nothing changed', r.fn, v_n;
    END IF;
    SELECT prosrc, concat_ws('|', proowner, proacl, provolatile, prosecdef, proconfig, pg_get_function_arguments(oid))
      INTO v_src, v_meta FROM pg_proc WHERE oid = v_oid;
    IF position(r.becomes IN v_src) = 0 AND position(r.was IN v_src) > 0 THEN
      RAISE NOTICE '%: undone already', r.fn;
      CONTINUE;
    END IF;
    IF length(v_src) - length(replace(v_src, r.becomes, '')) <> length(r.becomes) THEN
      RAISE EXCEPTION '% does not have the expected text exactly once (part %); nothing changed', r.fn, r.n;
    END IF;
    EXECUTE replace(pg_get_functiondef(v_oid), r.becomes, r.was);
    SELECT prosrc INTO v_now FROM pg_proc WHERE oid = v_oid;
    IF replace(v_now, r.was, r.becomes) IS DISTINCT FROM v_src OR v_now = v_src THEN
      RAISE EXCEPTION '%: more than the one part changed', r.fn;
    END IF;
    IF md5(substring(v_now FROM c_cost)) IS DISTINCT FROM md5(substring(v_src FROM c_cost)) THEN
      RAISE EXCEPTION '%: the cost part changed', r.fn;
    END IF;
    IF (SELECT concat_ws('|', proowner, proacl, provolatile, prosecdef, proconfig, pg_get_function_arguments(oid)) FROM pg_proc WHERE oid = v_oid) IS DISTINCT FROM v_meta
       OR (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = r.fn) <> 1 THEN
      RAISE EXCEPTION '%: owner, grants, settings or signature changed', r.fn;
    END IF;
    RAISE NOTICE '%: part % undone', r.fn, r.n;
  END LOOP;
END
$patch$;

NOTIFY pgrst, 'reload schema';
