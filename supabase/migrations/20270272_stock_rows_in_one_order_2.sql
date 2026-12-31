-- ============================================================================
-- Purchases, voids, undone returns and production take the stock rows in the
-- sale's order
-- ============================================================================
--
-- APPLY 20270262, 20270265, THIS FILE AND 20270274 TOGETHER, in that order, NEVER FEWER.
-- This one must not go live, or stay live, without 20270274: two voids of one bill at the
-- same instant would then put the units on the shelf twice but on the batches once.
--
-- 20270262 gave sales and dispatches one order for the rows they lock; 20270265
-- gave it to moves, trip ends, edits and returns. These six still took theirs in
-- their own order, so one of them and any other at the same instant, on the same
-- items, could lock each other out:
--
--   process_purchase            the item, then its stock row (a sale: the other way)
--   process_purchase_return     the batches first
--   void_sale                   the batches first, and the bill's order
--   unvoid_sale                 the bill's order
--   reverse_sales_return        the bill's order, and batches before items
--   complete_production_order   the recipe's order, then what is made
--
-- The one order: item by item in the order of the product id; for each, its stock
-- row, then the item's own row; batches only after all of these.
--
-- In a deadlock Postgres refuses one of the two (40P01) and writes nothing of it;
-- stock, cost and money were never wrong because of it.
--
-- Not changed: what is written. One block is put into each function and nothing is
-- taken out. The block only takes locks, and makes a stock row at 0 where the
-- function was about to make one. Quantities, movements, batches, cost, totalCogs,
-- profit, balances, answers and refusals are the same (compared row by row in the
-- test). Same signatures, CREATE OR REPLACE: owner, grants, SECURITY DEFINER,
-- volatility and settings are checked. Each body must be the one this was written
-- for (md5), or the whole run stops. Run twice, the second run changes nothing. No
-- table, trigger or row changes.
--
-- Needs 20270265 (and so 20270262, 20270261, 20270260).
--
-- Undo: supabase/tests/same_document_waits_undo.sql, which takes 20270274 and this one out
--       together; then 20270265, then 20270262. This one's own undo
--       (stock_rows_in_one_order_2_undo.sql, exact) refuses while 20270274 is in.
-- Test: supabase/tests/stock_rows_in_one_order_2_local.sh
-- ============================================================================

SET LOCAL lock_timeout = '10s';

DO $patch$
DECLARE
  r      record;
  v_oid  oid;
  v_n    int;
  v_src  text;
  v_now  text;
  v_meta text;
BEGIN
  -- the order these follow
  FOR r IN SELECT proname, prosrc FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname IN ('transfer_inventory_atomic', 'reconcile_vehicle_route', 'edit_sale', 'process_sales_return') LOOP
    IF position('stock_rows_in_one_order (20270265)' IN r.prosrc) = 0 THEN
      RAISE EXCEPTION 'apply 20270265 first: % does not have it; nothing changed', r.proname;
    END IF;
  END LOOP;

  FOR r IN SELECT * FROM (VALUES
    (1, 'process_purchase', '85d51ed69a2d3c7d1738c8d7a7b7b2f7',
$was$  -- product_id dropped from this INSERT: linked_product_id is the only
$was$,
$new$  -- stock_rows_in_one_order (20270272): the item's stock row, then the item, before the line, its
  -- batch and the cost: a sale's order (20270262). The row is made at 0 when it has none.
  IF p_product_id IS NOT NULL THEN
    INSERT INTO public.inventory_balances (location_id, product_id, quantity, tenant_id)
    SELECT v_target_location, p.id, 0, v_tenant_id FROM public.products p
     WHERE p.id = p_product_id AND v_target_location IS NOT NULL AND p_quantity >= 0 ON CONFLICT DO NOTHING;
    PERFORM 1 FROM public.inventory_balances WHERE location_id = v_target_location AND product_id = p_product_id FOR UPDATE;
    PERFORM 1 FROM public.products WHERE id = p_product_id FOR NO KEY UPDATE;
  END IF;

  -- product_id dropped from this INSERT: linked_product_id is the only
$new$),
    (2, 'process_purchase_return', '44e36f0fa3bef5b1647e7556e773c753',
$was$  -- ── Batches ───────────────────────────────────────────────────────────────
$was$,
$new$  -- stock_rows_in_one_order (20270272): the item's stock row, then the item, before its batches.
  PERFORM 1 FROM public.inventory_balances WHERE location_id = v_target_location AND product_id = p_product_id FOR UPDATE;
  PERFORM 1 FROM public.products WHERE id = p_product_id FOR NO KEY UPDATE;

  -- ── Batches ───────────────────────────────────────────────────────────────
$new$),
    (3, 'void_sale', '6493f0a759db5005d7aa8da444c21296',
$was$  FOR v_consumption IN SELECT * FROM public.sale_batch_consumption WHERE sale_id = p_id LOOP
$was$,
$new$  -- stock_rows_in_one_order (20270272): the stock row of every item on the bill, then the item, in
  -- the sale's order (20270262) and before their batches. Nothing is counted and no row is made here.
  DECLARE v_lock text;
  BEGIN
    FOR v_lock IN
      SELECT z.id FROM (
        SELECT si.product_id AS id FROM public.sale_items si WHERE si.sale_id = p_id
        UNION ALL
        SELECT x.id FROM jsonb_to_recordset(CASE WHEN jsonb_typeof(v_sale.items) = 'array' THEN v_sale.items ELSE '[]'::jsonb END) AS x(id TEXT)
        UNION ALL
        SELECT c.product_id FROM public.sale_batch_consumption c WHERE c.sale_id = p_id
      ) z WHERE z.id IS NOT NULL GROUP BY z.id ORDER BY z.id COLLATE "C" LOOP
      PERFORM 1 FROM public.inventory_balances WHERE location_id = v_location AND product_id = v_lock FOR UPDATE;
      PERFORM 1 FROM public.products WHERE id = v_lock FOR NO KEY UPDATE;
    END LOOP;
  END;

  FOR v_consumption IN SELECT * FROM public.sale_batch_consumption WHERE sale_id = p_id LOOP
$new$),
    (4, 'unvoid_sale', 'bc595af2d54eba0b6845591b598b6389',
$was$  FOR item IN
$was$,
$new$  -- stock_rows_in_one_order (20270272): the stock row of every item on the bill, then the item, in
  -- the sale's order (20270262) and before their batches. Nothing is counted here. A row is made at
  -- 0 only where the lines below make one: not for an item a return already put back whole.
  IF v_sale.fulfillment_status IS DISTINCT FROM 'PENDING_DISPATCH' THEN
    DECLARE v_lock text; v_new boolean;
    BEGIN
      FOR v_lock, v_new IN
        SELECT z.id, SUM(z.qty) > COALESCE((v_returned->>z.id)::numeric, 0) OR MIN(z.qty) <= 0 FROM (
          SELECT si.product_id AS id, COALESCE(si.quantity, 0) AS qty FROM public.sale_items si
           WHERE si.sale_id = p_id AND si.deleted_at IS NULL
          UNION ALL
          SELECT x.id, x.quantity
            FROM jsonb_to_recordset(CASE WHEN jsonb_typeof(v_sale.items) = 'array' THEN v_sale.items ELSE '[]'::jsonb END) AS x(id TEXT, quantity NUMERIC)
           WHERE COALESCE(x.quantity, 0) > 0
             AND NOT EXISTS (SELECT 1 FROM public.sale_items s2 WHERE s2.sale_id = p_id AND s2.deleted_at IS NULL)
        ) z WHERE z.id IS NOT NULL GROUP BY z.id ORDER BY z.id COLLATE "C" LOOP
        IF v_new AND v_location IS NOT NULL THEN
          INSERT INTO public.inventory_balances (location_id, product_id, quantity, tenant_id)
          SELECT v_location, p.id, 0, v_sale.tenant_id FROM public.products p WHERE p.id = v_lock ON CONFLICT DO NOTHING;
        END IF;
        PERFORM 1 FROM public.inventory_balances WHERE location_id = v_location AND product_id = v_lock FOR UPDATE;
        PERFORM 1 FROM public.products WHERE id = v_lock FOR NO KEY UPDATE;
      END LOOP;
    END;
  END IF;

  FOR item IN
$new$),
    (5, 'reverse_sales_return', 'f810baeac8c50f1b6851215492699b53',
$was$  -- Stock leaves again.
$was$,
$new$  -- stock_rows_in_one_order (20270272): the stock row of every item the return touched, then the
  -- item, in the sale's order (20270262) and before their batches. Nothing is counted, no row made.
  DECLARE v_lock text;
  BEGIN
    FOR v_lock IN
      SELECT z.id FROM (
        SELECT si.product_id AS id FROM public.sales_return_items si WHERE si.return_id = p_return_id
        UNION ALL
        SELECT e.it->>'product_id' FROM jsonb_array_elements(COALESCE(v_ret.batch_restores, '[]'::jsonb)) AS e(it)
        UNION ALL
        SELECT b.product_id FROM jsonb_array_elements(COALESCE(v_ret.added_batches, '[]'::jsonb)) AS e(it)
          JOIN public.product_batches b ON b.id = (e.it->>'batch_id')::uuid
      ) z WHERE z.id IS NOT NULL GROUP BY z.id ORDER BY z.id COLLATE "C" LOOP
      PERFORM 1 FROM public.inventory_balances WHERE location_id = v_location AND product_id = v_lock FOR UPDATE;
      PERFORM 1 FROM public.products WHERE id = v_lock FOR NO KEY UPDATE;
    END LOOP;
  END;

  -- Stock leaves again.
$new$),
    (6, 'complete_production_order', '6f57bd910b4cdae15e6869403aaddf43',
$was$          v_mat.qty_consumed, v_avail));
    END IF;
  END LOOP;

$was$,
$new$          v_mat.qty_consumed, v_avail));
    END IF;
  END LOOP;

  -- stock_rows_in_one_order (20270272): the stock row of every raw material and of what is made, at
  -- the place adjust_inventory_atomic picks, then the item, in the sale's order (20270262). Nothing
  -- is counted here. A row is made at 0 only for what is made, when it has none.
  DECLARE v_lock text; v_new boolean; v_at uuid;
  BEGIN
    SELECT id INTO v_at FROM public.inventory_locations WHERE tenant_id = p_tenant_id AND type = 'WAREHOUSE' LIMIT 1;
    v_at := COALESCE(v_at, '00000000-0000-0000-0000-000000000001');
    FOR v_lock, v_new IN
      SELECT z.id, bool_and(z.is_new) FROM (
        SELECT m.raw_product_id AS id, false AS is_new FROM public.production_order_materials m WHERE m.production_order_id = p_order_id
        UNION ALL
        SELECT v_order.finished_product_id, true
      ) z WHERE z.id IS NOT NULL GROUP BY z.id ORDER BY z.id COLLATE "C" LOOP
      IF v_new THEN
        INSERT INTO public.inventory_balances (location_id, product_id, quantity, tenant_id)
        SELECT v_at, p.id, 0, p_tenant_id FROM public.products p WHERE p.id = v_lock ON CONFLICT DO NOTHING;
      END IF;
      PERFORM 1 FROM public.inventory_balances WHERE location_id = v_at AND product_id = v_lock FOR UPDATE;
      PERFORM 1 FROM public.products WHERE id = v_lock FOR NO KEY UPDATE;
    END LOOP;
  END;

$new$)
  ) f(n, fn, live, was, becomes) ORDER BY n LOOP
    SELECT count(*), min(oid::bigint)::oid INTO v_n, v_oid FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = r.fn;
    IF v_n <> 1 THEN
      RAISE EXCEPTION '% has % versions here, not one; nothing changed', r.fn, v_n;
    END IF;
    SELECT prosrc, concat_ws('|', proowner, proacl, provolatile, prosecdef, proconfig, pg_get_function_arguments(oid))
      INTO v_src, v_meta FROM pg_proc WHERE oid = v_oid;
    IF md5(replace(v_src, r.becomes, r.was)) = r.live AND position(r.becomes IN v_src) > 0 THEN
      RAISE NOTICE '%: already has it', r.fn;
      CONTINUE;
    END IF;
    IF md5(v_src) <> r.live THEN
      RAISE EXCEPTION '% is not the body this was written for (md5 %); nothing changed', r.fn, md5(v_src);
    END IF;
    IF length(v_src) - length(replace(v_src, r.was, '')) <> length(r.was) OR position(r.was IN r.becomes) = 0 THEN
      RAISE EXCEPTION '% does not have the expected text exactly once; nothing changed', r.fn;
    END IF;
    EXECUTE replace(pg_get_functiondef(v_oid), r.was, r.becomes);
    SELECT prosrc INTO v_now FROM pg_proc WHERE oid = v_oid;
    IF v_now IS DISTINCT FROM replace(v_src, r.was, r.becomes) OR v_now = v_src THEN
      RAISE EXCEPTION '%: more than the one part changed', r.fn;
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
