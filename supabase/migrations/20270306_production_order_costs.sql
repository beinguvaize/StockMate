-- ============================================================================
-- Completing a production order uses up its materials' batches and sets costs;
-- changing its quantity counts a material on two lines once
-- ============================================================================
--
-- complete_production_order took materials out of stock but left their batches
-- open, so later sales and the average cost still counted stock that was gone;
-- it priced them at the cost price, not at the batches; and it gave the finished
-- item a batch without bringing its cost price up to date.
--
-- Now:
--   * Materials are taken by adjust_inventory_atomic with p_consume_batches: its
--     batch order is the sale's. No second copy of that order is written here;
--     what was taken is read off the batches afterwards.
--   * The material cost is the cost of those batches. What no batch covers is
--     priced at the cost price, as in a sale.
--   * recompute_product_cost then sets the cost price of each material and of
--     the finished item. It stays the only writer of a cost price; a material
--     with no open batch left keeps the one it had.
--   * One finished batch, at total cost / quantity made, as before.
--   * Check, taking and finished item all use the main store: the oldest warehouse that
--     is not deleted (a deleted one only when the shop has no other). Before, stock in
--     every place was counted but only one was taken from (and that one stopped at 0).
--     - Stock at the shared place counts as in the main store and is used up first:
--       that is where the stock of a shop with no warehouse was put, and no screen
--       moves it. A database without that place: nothing is looked for there.
--     - A shop with no warehouse gets the one its first sale would make, once the
--       materials are there. With no materials it is told so.
--     - Materials in a second warehouse or on a van are not taken: the count of that
--       place would go wrong with nobody told. The refusal says how much is
--       elsewhere and to move it (Inventory, Transfer stock).
--   * The order is locked: a second completion waits and is told it is already
--     completed. Every shortage is listed before anything is written.
--   * Deleted orders, materials and cost lines are left out.
--   * Stock rows are locked in the order sales and moves use (20270262, 20270265).
--     What is made, and each material, has its row made at 0 before it is locked, as in
--     20270272: a sale or purchase of a new item at that moment waits instead of one of
--     the two being refused.
--   * A cancelled order is refused.
--
-- set_production_order_qty (Edit quantity) gave EVERY row of a material the
-- recipe's total for it, so a recipe listing a material on two lines took it
-- twice. The rows now add up to that total, to 3 places, shared as they stood.
-- One row per material: the same figures as before.
--
-- Not changed: signatures, owner, grants, SECURITY DEFINER, search_path, the
-- answer's fields, movement reasons, the ledger (production posts nothing to
-- it), and every sale, purchase and return function. No table, trigger or row
-- changes: orders already completed keep the costs and batches they have.
--
-- With 20270272 and 20270274 (one lock order; the same document once): both also
-- change this function and want the body from before this file, so apply them,
-- as the set they belong to, BEFORE this one. This file accepts the body with or
-- without them and does both things itself. Once it is in, they stop with
-- nothing changed; undo this one before undoing them.
--
-- Run twice, the second run changes nothing.
-- Undo: supabase/tests/production_order_costs_undo.sql
-- Check, before and after the apply (reads only): supabase/tests/production_order_costs_check.sql
-- Test: supabase/tests/production_order_costs_local.sh
-- ============================================================================

SET LOCAL lock_timeout = '10s';

DO $patch$
DECLARE
  v_fn   text := 'public.complete_production_order(uuid,uuid)';
  v_md5  text;
  v_meta text;
BEGIN
  SELECT md5(prosrc), concat_ws('|', proowner, proacl, provolatile, prosecdef, proconfig, pg_get_function_arguments(oid))
    INTO v_md5, v_meta FROM pg_proc WHERE oid = to_regprocedure(v_fn);
  -- as 20270205 left it, the same after 20270272, after 20270274, or this file's own (a second run)
  IF v_md5 IS NULL OR v_md5 NOT IN ('6f57bd910b4cdae15e6869403aaddf43', '8a031dbb7a2b3df8e94132f184ab6d00', '959b20d7e3d8ddc1d07105e2127122f3', '117d5f42e317751096c6afe090569ea0') THEN
    RAISE EXCEPTION '20270306: complete_production_order is not the body this was written against (md5 %); nothing changed', v_md5;
  END IF;
  -- what it leans on: today's adjust_inventory_atomic or the one 20270262 makes, and recompute_product_cost
  IF NOT COALESCE((SELECT array_agg(md5(prosrc)) FROM pg_proc WHERE proname = 'adjust_inventory_atomic' AND pronamespace = 'public'::regnamespace)
       IN (ARRAY['603a93e007941efeb32a435981d6771d'], ARRAY['de9adff5526b6e39c0829f2a579fea6f']), false)
     OR (SELECT array_agg(md5(prosrc)) FROM pg_proc WHERE proname = 'recompute_product_cost' AND pronamespace = 'public'::regnamespace)
       IS DISTINCT FROM ARRAY['a821ae3c18ac21848e09122a31e2deac'] THEN
    RAISE EXCEPTION '20270306: adjust_inventory_atomic or recompute_product_cost is not the one this was written on; read it first. Nothing changed';
  END IF;
  EXECUTE $def$
CREATE OR REPLACE FUNCTION public.complete_production_order(p_order_id uuid, p_tenant_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_order         public.production_orders;
  v_mat           record;
  v_place         uuid;
  v_place_name    text;
  v_shared        uuid := '00000000-0000-0000-0000-000000000001';
  v_at_shared     numeric;
  v_id            text;
  v_short         text;
  v_open          jsonb;
  v_covered       numeric;
  v_line          numeric;
  v_material_cost numeric := 0;
  v_other_cost    numeric := 0;
  v_total         numeric;
  v_unit          numeric;
BEGIN
  IF NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Access denied';
  END IF;

  -- production_order_costs (20270306): a second completion waits here, then finds it completed.
  SELECT * INTO v_order FROM public.production_orders
   WHERE id = p_order_id AND tenant_id = p_tenant_id AND deleted_at IS NULL
   FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Production order not found');
  END IF;
  IF v_order.status = 'COMPLETED' THEN
    RETURN jsonb_build_object('success', false, 'error', 'Order already completed');
  END IF;
  IF v_order.status = 'CANCELLED' THEN RETURN jsonb_build_object('success', false, 'error', 'Order is cancelled'); END IF;
  IF COALESCE(v_order.qty_produced, 0) <= 0 THEN
    RETURN jsonb_build_object('success', false, 'error', 'Quantity produced must be greater than 0');
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.products WHERE id = v_order.finished_product_id AND tenant_id = p_tenant_id) THEN
    RETURN jsonb_build_object('success', false, 'error', 'The item this order makes was not found');
  END IF;

  -- The main store: the oldest warehouse, a deleted one only if there is no other; and with it what this shop has at the
  -- shared place, where adjust_inventory_atomic put the stock of a shop with no warehouse (a
  -- database without that place has no rows there). No screen moves stock out of the shared place,
  -- so it is used up first. A shop whose own warehouse has that id: a place like its others.
  SELECT id, name INTO v_place, v_place_name FROM public.inventory_locations
   WHERE tenant_id = p_tenant_id AND type = 'WAREHOUSE'
   ORDER BY (deleted_at IS NOT NULL), created_at ASC NULLS LAST LIMIT 1;
  IF EXISTS (SELECT 1 FROM public.inventory_locations WHERE id = v_shared AND tenant_id = p_tenant_id) THEN
    v_shared := NULL;
  END IF;

  PERFORM 1 FROM public.production_order_materials
   WHERE production_order_id = p_order_id AND tenant_id = p_tenant_id FOR UPDATE;

  -- A refusal takes back the rows made here at 0: nothing is written.
  BEGIN
    -- Item by item in the order of the id: its stock rows (the lower place id first), then the
    -- item. Batches only after all of these. The order sales and moves take them in (20270262,
    -- 20270265, 20270272). An item with no row in the main store gets one at 0 here: a sale or a
    -- purchase of it at the same moment makes that row too, then takes the item, and each would
    -- wait for the other.
    FOR v_id IN
      SELECT z.id FROM (
        SELECT m.raw_product_id AS id FROM public.production_order_materials m
         WHERE m.production_order_id = p_order_id AND m.tenant_id = p_tenant_id AND m.deleted_at IS NULL AND m.qty_consumed > 0
        UNION
        SELECT v_order.finished_product_id
      ) z ORDER BY z.id COLLATE "C"
    LOOP
      PERFORM 1 FROM public.inventory_balances
        WHERE product_id = v_id AND location_id IN (v_place, v_shared) AND tenant_id = p_tenant_id
        ORDER BY location_id FOR UPDATE;
      IF v_place IS NOT NULL THEN
        INSERT INTO public.inventory_balances (location_id, product_id, quantity, tenant_id)
        SELECT v_place, id, 0, p_tenant_id FROM public.products WHERE id = v_id AND tenant_id = p_tenant_id
        ON CONFLICT DO NOTHING;
        PERFORM 1 FROM public.inventory_balances WHERE location_id = v_place AND product_id = v_id FOR UPDATE;
      END IF;
      PERFORM 1 FROM public.products WHERE id = v_id AND tenant_id = p_tenant_id FOR NO KEY UPDATE;
    END LOOP;

    -- Every shortage, before anything is written. To 6 places: a stock row is double precision.
    SELECT string_agg(format('%s needs %s and has %s there%s', COALESCE(p.name, 'a material'), trim_scale(n.need), trim_scale(n.have),
                             CASE WHEN n.elsewhere > 0 THEN format(' (%s more in other places)', trim_scale(n.elsewhere)) ELSE '' END),
                      '; ' ORDER BY p.name, n.id)
           || CASE WHEN bool_or(n.elsewhere > 0) AND v_place IS NOT NULL
                   THEN format('. Move what is missing to %s first (Inventory, Transfer stock), then complete it again.', v_place_name) ELSE '' END
      INTO v_short
      FROM (
        SELECT m.id, m.need, ROUND(COALESCE(b.have, 0), 6) AS have, ROUND(COALESCE(b.elsewhere, 0), 6) AS elsewhere
          FROM (SELECT raw_product_id AS id, SUM(qty_consumed) AS need FROM public.production_order_materials
                 WHERE production_order_id = p_order_id AND tenant_id = p_tenant_id AND deleted_at IS NULL AND qty_consumed > 0
                 GROUP BY raw_product_id) m
          LEFT JOIN LATERAL (
            SELECT SUM(x.quantity::numeric) FILTER (WHERE x.location_id IN (v_place, v_shared)) AS have,
                   SUM(x.quantity::numeric) FILTER (WHERE (x.location_id IN (v_place, v_shared)) IS NOT TRUE) AS elsewhere
              FROM public.inventory_balances x WHERE x.product_id = m.id AND x.tenant_id = p_tenant_id) b ON true
      ) n LEFT JOIN public.products p ON p.id = n.id AND p.tenant_id = p_tenant_id
     WHERE n.have < n.need;
    IF v_short IS NOT NULL THEN
      RAISE EXCEPTION USING ERRCODE = 'BL306', MESSAGE = 'short';
    END IF;
  EXCEPTION WHEN SQLSTATE 'BL306' THEN
    RETURN jsonb_build_object('success', false,
      'error', format('Not enough stock in %s: %s', COALESCE(v_place_name, 'the main store'), v_short));
  END;

  IF v_place IS NULL THEN   -- as process_sale does, so that what is made can be sold
    INSERT INTO public.inventory_locations (id, tenant_id, name, type)
    VALUES (gen_random_uuid(), p_tenant_id, 'Main Warehouse', 'WAREHOUSE')
    RETURNING id INTO v_place;
  END IF;

  FOR v_mat IN
    SELECT m.id, m.raw_product_id, m.qty_consumed, COALESCE(p."costPrice", 0) AS cost_price
      FROM public.production_order_materials m
      JOIN public.products p ON p.id = m.raw_product_id AND p.tenant_id = p_tenant_id
     WHERE m.production_order_id = p_order_id AND m.tenant_id = p_tenant_id AND m.deleted_at IS NULL AND m.qty_consumed > 0
     ORDER BY m.raw_product_id COLLATE "C", m.created_at, m.id
  LOOP
    -- adjust_inventory_atomic uses up the batches, in the order a sale does. What it took is read
    -- off the batches themselves, so the order of use is written down in one place only.
    SELECT COALESCE(jsonb_object_agg(b.id, b.qty_remaining), '{}'::jsonb) INTO v_open
      FROM (SELECT id, qty_remaining FROM public.product_batches
             WHERE tenant_id = p_tenant_id AND product_id = v_mat.raw_product_id
               AND deleted_at IS NULL AND qty_remaining > 0
             ORDER BY id FOR UPDATE) b;

    SELECT GREATEST(LEAST(v_mat.qty_consumed, ROUND(quantity::numeric, 6)), 0) INTO v_at_shared
      FROM public.inventory_balances
     WHERE product_id = v_mat.raw_product_id AND location_id = v_shared AND tenant_id = p_tenant_id;
    v_at_shared := COALESCE(v_at_shared, 0);
    IF v_at_shared > 0 THEN
      PERFORM public.adjust_inventory_atomic(
        p_product_id      := v_mat.raw_product_id,
        p_location_id     := v_shared,
        p_amount          := -v_at_shared,
        p_reason          := 'Production consume',
        p_tenant_id       := p_tenant_id,
        p_consume_batches := true
      );
    END IF;
    IF v_mat.qty_consumed > v_at_shared THEN
      PERFORM public.adjust_inventory_atomic(
        p_product_id      := v_mat.raw_product_id,
        p_location_id     := v_place,
        p_amount          := v_at_shared - v_mat.qty_consumed,
        p_reason          := 'Production consume',
        p_tenant_id       := p_tenant_id,
        p_consume_batches := true
      );
    END IF;

    SELECT COALESCE(SUM((v_open ->> b.id::text)::numeric - b.qty_remaining), 0),
           COALESCE(SUM(((v_open ->> b.id::text)::numeric - b.qty_remaining) * b.unit_cost), 0)
      INTO v_covered, v_line
      FROM public.product_batches b
     WHERE b.tenant_id = p_tenant_id AND b.product_id = v_mat.raw_product_id AND v_open ? b.id::text;
    IF v_covered <> LEAST(v_mat.qty_consumed, (SELECT COALESCE(SUM(value::numeric), 0) FROM jsonb_each_text(v_open))) THEN
      RAISE EXCEPTION 'Stock changed while this order was being completed. Nothing was changed. Try again.'
        USING ERRCODE = 'serialization_failure';
    END IF;

    -- What no batch covers is priced at the cost price, as in a sale.
    v_line := v_line + (v_mat.qty_consumed - v_covered) * v_mat.cost_price;

    UPDATE public.production_order_materials
       SET unit_cost_at_build = v_line / v_mat.qty_consumed,
           line_cost = v_line
     WHERE id = v_mat.id;

    v_material_cost := v_material_cost + v_line;
  END LOOP;

  -- After the last line, so a material listed twice has one cost price for both lines.
  FOR v_id IN
    SELECT DISTINCT m.raw_product_id FROM public.production_order_materials m
     WHERE m.production_order_id = p_order_id AND m.tenant_id = p_tenant_id AND m.deleted_at IS NULL AND m.qty_consumed > 0
  LOOP
    PERFORM public.recompute_product_cost(p_tenant_id, v_id);
  END LOOP;

  SELECT COALESCE(SUM(amount), 0) INTO v_other_cost
  FROM public.production_costs
  WHERE production_order_id = p_order_id AND tenant_id = p_tenant_id AND deleted_at IS NULL;

  v_total := v_material_cost + v_other_cost;
  v_unit  := v_total / v_order.qty_produced;

  -- No p_consume_batches and no cost here: the finished item's one batch is the row below.
  PERFORM public.adjust_inventory_atomic(
    p_product_id  := v_order.finished_product_id,
    p_location_id := v_place,
    p_amount      := v_order.qty_produced,
    p_reason      := 'Production output',
    p_tenant_id   := p_tenant_id
  );

  INSERT INTO public.product_batches
    (product_id, tenant_id, unit_cost, qty_received, qty_remaining, received_date, manufacturing_date, note)
  VALUES
    (v_order.finished_product_id, p_tenant_id, v_unit, v_order.qty_produced, v_order.qty_produced,
     current_date, current_date, 'Manufactured');
  PERFORM public.recompute_product_cost(p_tenant_id, v_order.finished_product_id);

  UPDATE public.production_orders
     SET material_cost = v_material_cost,
         other_cost    = v_other_cost,
         total_cost    = v_total,
         unit_cost     = v_unit,
         status        = 'COMPLETED'
   WHERE id = p_order_id;

  RETURN jsonb_build_object('success', true,
    'material_cost', v_material_cost, 'other_cost', v_other_cost,
    'total_cost', v_total, 'unit_cost', v_unit);
END;
$function$;
$def$;
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure(v_fn)) IS DISTINCT FROM '117d5f42e317751096c6afe090569ea0' THEN
    RAISE EXCEPTION '20270306: complete_production_order did not come out as expected; nothing changed';
  END IF;
  IF (SELECT concat_ws('|', proowner, proacl, provolatile, prosecdef, proconfig, pg_get_function_arguments(oid))
        FROM pg_proc WHERE oid = to_regprocedure(v_fn)) IS DISTINCT FROM v_meta
     OR (SELECT count(*) FROM pg_proc WHERE proname = 'complete_production_order' AND pronamespace = 'public'::regnamespace) <> 1 THEN
    RAISE EXCEPTION '20270306: owner, grants, settings or signature changed; nothing changed';
  END IF;
END
$patch$;

-- ── the quantity of a draft ────────────────────────────────────────────────
DO $patch$
DECLARE
  v_fn   text := 'public.set_production_order_qty(uuid,uuid,numeric)';
  v_md5  text;
  v_meta text;
BEGIN
  SELECT md5(prosrc), concat_ws('|', proowner, proacl, provolatile, prosecdef, proconfig, pg_get_function_arguments(oid))
    INTO v_md5, v_meta FROM pg_proc WHERE oid = to_regprocedure(v_fn);
  IF v_md5 IS NULL OR v_md5 NOT IN ('5cca97d5863f79edd3519f3a747a7eb8', '10d2d89cf9bf175da377824739956466') THEN
    RAISE EXCEPTION '20270306: set_production_order_qty is not the body this was written against (md5 %); nothing changed', v_md5;
  END IF;
  EXECUTE $def$
CREATE OR REPLACE FUNCTION public.set_production_order_qty(p_order_id uuid, p_tenant_id uuid, p_qty numeric)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_order   public.production_orders;
  v_bom     public.bom;
  v_old     numeric;
  v_mat     record;
  v_new     numeric;
  v_rows    int;
  v_changed int := 0;
BEGIN
  IF NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Access denied';
  END IF;
  IF p_qty IS NULL OR p_qty <= 0 THEN
    RETURN jsonb_build_object('success', false, 'error', 'Quantity must be more than 0');
  END IF;

  SELECT * INTO v_order FROM public.production_orders
   WHERE id = p_order_id AND tenant_id = p_tenant_id AND deleted_at IS NULL
   FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Production order not found');
  END IF;
  IF v_order.status = 'COMPLETED' THEN
    RETURN jsonb_build_object('success', false, 'error', 'Order already completed');
  END IF;

  v_old := COALESCE(v_order.qty_produced, 0);

  IF v_order.bom_id IS NOT NULL THEN
    SELECT * INTO v_bom FROM public.bom
     WHERE id = v_order.bom_id AND tenant_id = p_tenant_id AND deleted_at IS NULL;
  END IF;

  PERFORM 1 FROM public.production_order_materials m
   WHERE m.production_order_id = p_order_id AND m.tenant_id = p_tenant_id AND m.deleted_at IS NULL
   FOR UPDATE;

  -- production_order_costs (20270306): once per material, not per row. A recipe can list a
  -- material twice; its rows together then hold the recipe's total.
  FOR v_mat IN
    SELECT m.raw_product_id, SUM(COALESCE(m.qty_consumed, 0)) AS qty_consumed
      FROM public.production_order_materials m
     WHERE m.production_order_id = p_order_id AND m.tenant_id = p_tenant_id
       AND m.deleted_at IS NULL
     GROUP BY m.raw_product_id
  LOOP
    v_new := NULL;

    IF v_bom.id IS NOT NULL AND COALESCE(v_bom.output_qty, 0) > 0 THEN
      SELECT ROUND(SUM(c.quantity
                       * CASE WHEN c.unit = 'SECONDARY' AND COALESCE(p.conversion_factor, 0) > 0
                              THEN p.conversion_factor ELSE 1 END)
                   * p_qty / v_bom.output_qty, 3)
        INTO v_new
        FROM public.bom_components c
        LEFT JOIN public.products p ON p.id = c.raw_product_id AND p.tenant_id = p_tenant_id
       WHERE c.bom_id = v_bom.id AND c.tenant_id = p_tenant_id AND c.deleted_at IS NULL
         AND c.raw_product_id = v_mat.raw_product_id;
    END IF;

    IF v_new IS NULL AND v_old > 0 THEN
      v_new := ROUND(COALESCE(v_mat.qty_consumed, 0) * p_qty / v_old, 3);
    END IF;

    IF v_new IS NOT NULL THEN
      -- Shared over its rows as they stood (all on the first when they held nothing). Each row is the
      -- rounded running total less the one before it, so the rows add up to v_new exactly.
      WITH w AS (
        SELECT m.id, CASE WHEN v_mat.qty_consumed > 0 THEN COALESCE(m.qty_consumed, 0)
                          WHEN row_number() OVER (ORDER BY m.created_at, m.id) = 1 THEN 1 ELSE 0 END AS part, m.created_at
          FROM public.production_order_materials m
         WHERE m.production_order_id = p_order_id AND m.tenant_id = p_tenant_id
           AND m.deleted_at IS NULL AND m.raw_product_id = v_mat.raw_product_id
      ), c AS (
        SELECT id, part, SUM(part) OVER (ORDER BY created_at, id) AS upto, SUM(part) OVER () AS whole FROM w
      )
      UPDATE public.production_order_materials m
         SET qty_consumed = ROUND(v_new * c.upto / c.whole, 3) - ROUND(v_new * (c.upto - c.part) / c.whole, 3)
        FROM c
       WHERE m.id = c.id
         AND m.qty_consumed IS DISTINCT FROM ROUND(v_new * c.upto / c.whole, 3) - ROUND(v_new * (c.upto - c.part) / c.whole, 3);
      GET DIAGNOSTICS v_rows = ROW_COUNT;
      v_changed := v_changed + v_rows;
    END IF;
  END LOOP;

  UPDATE public.production_orders
     SET qty_produced = p_qty
   WHERE id = p_order_id;

  RETURN jsonb_build_object('success', true, 'qty', p_qty, 'materials_rescaled', v_changed);
END;
$function$;
$def$;
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure(v_fn)) IS DISTINCT FROM '10d2d89cf9bf175da377824739956466'
     OR (SELECT concat_ws('|', proowner, proacl, provolatile, prosecdef, proconfig, pg_get_function_arguments(oid))
           FROM pg_proc WHERE oid = to_regprocedure(v_fn)) IS DISTINCT FROM v_meta
     OR (SELECT count(*) FROM pg_proc WHERE proname = 'set_production_order_qty' AND pronamespace = 'public'::regnamespace) <> 1 THEN
    RAISE EXCEPTION '20270306: set_production_order_qty did not come out as expected; nothing changed';
  END IF;
END
$patch$;

NOTIFY pgrst, 'reload schema';
