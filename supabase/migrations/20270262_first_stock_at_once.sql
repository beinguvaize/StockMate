-- ============================================================================
-- Stock moved at the same moment: no refused bill, no deadlock, no id twice
-- ============================================================================
--
-- APPLY THIS TOGETHER WITH 20270265, that one right after it; never this one alone.
-- Here sales and dispatches start to take their stock rows in the order of the
-- product id; returns, edits, moves between places and trip ends do so only in
-- 20270265. With this file alone a sale and a return of the same two products at
-- the same instant lock each other out MORE often than before (measured).
--
-- Follows 20270261 (process_sale, dispatch_sale) and goes on AFTER it. Three
-- faults in which a sale, return, edit or count fails for a reason nobody at
-- the counter can see. In each the failed call writes nothing and can be sent
-- again; stock, cost and money were never wrong because of them.
--
-- 1. A product's first stock row at a place. inventory_balances has two unique
--    keys, and ON CONFLICT names one. When two calls make the row in the same
--    instant the loser can meet the other key: duplicate key, all of it refused.
--      adjust_inventory_atomic   can fail   the same statement once more: the
--      process_sales_return      can fail     row is there now, so it adds to it
--      edit_sale                 can fail   20270261's line and its guard
--      unvoid_sale               cannot     the sale made the row: not changed
--      transfer_inventory_atomic cannot     moves of one product wait for each
--                                           other at the source: not changed
--    (each raced 4,000 calls, 8 at once; see the test)
--
-- 2. Two bills with the same two products in the opposite order. Each takes its
--    first product's rows and waits for the other's: a deadlock, and one bill is
--    refused (40P01). process_sale and dispatch_sale now take the stock row and
--    the product row of every line first, in the order of the product id, and
--    only then go through the lines as before. The block counts nothing. The
--    loop, its order and the cost part (compared by md5) do not change.
--
-- 3. The id of a stock movement in adjust_inventory_atomic was the second plus
--    5 hex digits: 1,048,576 ids a second, for all shops together, and one
--    transaction has one second. Adding 500 products in one go
--    (bulk_add_products) met the same id twice in about 1 of 9 tries, and all
--    500 were refused. tg_product_batches_log_movement, the trigger that writes a
--    movement for stock added as a batch, made its ids the same way, so a return
--    or a count could still fail through it. Both now end in a uuid, as the other
--    functions' ids do. Nothing reads the parts of this id.
--
-- Not changed: quantities, movements, batches taken, cost, totalCogs, profit.
-- Same signatures, CREATE OR REPLACE: owner, grants, SECURITY DEFINER,
-- volatility and settings are checked. Each body is read from the database this
-- runs on; a part that is not there exactly once stops the whole run. Run twice,
-- the second run changes nothing. No table, trigger or row changes.
--
-- 20270260 checks the md5 of adjust_inventory_atomic: apply that one before this.
--
-- Undo: supabase/tests/first_stock_at_once_undo.sql (exact, back to 20270261;
--       undo this before 20270261)
-- Test: supabase/tests/first_stock_at_once_local.sh
-- ============================================================================

SET LOCAL lock_timeout = '10s';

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
  -- 20270261 first: it looks for the line this file adds a second time
  FOR r IN SELECT proname, prosrc FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname IN ('process_sale', 'dispatch_sale') LOOP
    IF position('first_sales_at_once (20270261)' IN r.prosrc) = 0 THEN
      RAISE EXCEPTION 'apply 20270261 first: % does not have it; nothing changed', r.proname;
    END IF;
  END LOOP;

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
    IF position(r.becomes IN v_src) > 0 THEN
      RAISE NOTICE '%: already has it', r.fn;
      CONTINUE;
    END IF;
    IF length(v_src) - length(replace(v_src, r.was, '')) <> length(r.was) THEN
      RAISE EXCEPTION '% does not have the expected text exactly once (part %); nothing changed', r.fn, r.n;
    END IF;
    EXECUTE replace(pg_get_functiondef(v_oid), r.was, r.becomes);
    SELECT prosrc INTO v_now FROM pg_proc WHERE oid = v_oid;
    IF replace(v_now, r.becomes, r.was) IS DISTINCT FROM v_src OR v_now = v_src THEN
      RAISE EXCEPTION '%: more than the one part changed', r.fn;
    END IF;
    IF md5(substring(v_now FROM c_cost)) IS DISTINCT FROM md5(substring(v_src FROM c_cost)) THEN
      RAISE EXCEPTION '%: the cost part changed', r.fn;
    END IF;
    IF (SELECT concat_ws('|', proowner, proacl, provolatile, prosecdef, proconfig, pg_get_function_arguments(oid)) FROM pg_proc WHERE oid = v_oid) IS DISTINCT FROM v_meta
       OR (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = r.fn) <> 1 THEN
      RAISE EXCEPTION '%: owner, grants, settings or signature changed', r.fn;
    END IF;
    RAISE NOTICE '%: part % done', r.fn, r.n;
  END LOOP;
END
$patch$;

NOTIFY pgrst, 'reload schema';
