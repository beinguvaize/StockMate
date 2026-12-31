-- Undo 20270306: complete_production_order and set_production_order_qty back as they
-- were, exactly (md5). Where
-- 20270272 and 20270274 are in, back to the body they made; undo this one before them.
-- Orders completed in between keep their costs and batches.
SET LOCAL lock_timeout = '10s';

DO $patch$
DECLARE
  v_fn   text := 'public.complete_production_order(uuid,uuid)';
  v_md5  text;
  v_meta text;
  v_want text := '6f57bd910b4cdae15e6869403aaddf43';
BEGIN
  SELECT md5(prosrc), concat_ws('|', proowner, proacl, provolatile, prosecdef, proconfig, pg_get_function_arguments(oid))
    INTO v_md5, v_meta FROM pg_proc WHERE oid = to_regprocedure(v_fn);
  IF v_md5 IS DISTINCT FROM '117d5f42e317751096c6afe090569ea0' THEN
    RAISE EXCEPTION 'undo of 20270306: complete_production_order is not the body that file made (md5 %); nothing changed', v_md5;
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
  v_material_cost numeric := 0;
  v_other_cost    numeric := 0;
  v_total         numeric;
  v_unit          numeric;
  v_avail         numeric;
  v_cost          numeric;
BEGIN
  IF NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Access denied';
  END IF;
  SELECT * INTO v_order FROM public.production_orders
   WHERE id = p_order_id AND tenant_id = p_tenant_id;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Production order not found');
  END IF;
  IF v_order.status = 'COMPLETED' THEN
    RETURN jsonb_build_object('success', false, 'error', 'Order already completed');
  END IF;
  IF COALESCE(v_order.qty_produced, 0) <= 0 THEN
    RETURN jsonb_build_object('success', false, 'error', 'Quantity produced must be greater than 0');
  END IF;

  FOR v_mat IN
    SELECT id, raw_product_id, qty_consumed FROM public.production_order_materials
    WHERE production_order_id = p_order_id
  LOOP
    SELECT COALESCE(SUM(quantity), 0) INTO v_avail
    FROM public.inventory_balances
    WHERE product_id = v_mat.raw_product_id AND tenant_id = p_tenant_id;
    IF v_avail < v_mat.qty_consumed THEN
      RETURN jsonb_build_object('success', false,
        'error', format('Insufficient stock for a raw material (need %s, have %s)',
          v_mat.qty_consumed, v_avail));
    END IF;
  END LOOP;

  FOR v_mat IN
    SELECT id, raw_product_id, qty_consumed FROM public.production_order_materials
    WHERE production_order_id = p_order_id
  LOOP
    SELECT COALESCE("costPrice", 0) INTO v_cost FROM public.products WHERE id = v_mat.raw_product_id;
    v_cost := COALESCE(v_cost, 0);

    PERFORM public.adjust_inventory_atomic(
      p_product_id  := v_mat.raw_product_id,
      p_location_id := NULL,
      p_amount      := -v_mat.qty_consumed,
      p_reason      := 'Production consume',
      p_tenant_id   := p_tenant_id
    );

    UPDATE public.production_order_materials
       SET unit_cost_at_build = v_cost,
           line_cost = v_cost * v_mat.qty_consumed
     WHERE id = v_mat.id;

    v_material_cost := v_material_cost + (v_cost * v_mat.qty_consumed);
  END LOOP;

  SELECT COALESCE(SUM(amount), 0) INTO v_other_cost
  FROM public.production_costs WHERE production_order_id = p_order_id;

  v_total := v_material_cost + v_other_cost;
  v_unit  := v_total / v_order.qty_produced;

  PERFORM public.adjust_inventory_atomic(
    p_product_id  := v_order.finished_product_id,
    p_location_id := NULL,
    p_amount      := v_order.qty_produced,
    p_reason      := 'Production output',
    p_tenant_id   := p_tenant_id
  );

  INSERT INTO public.product_batches
    (product_id, tenant_id, unit_cost, qty_received, qty_remaining, received_date, manufacturing_date, note)
  VALUES
    (v_order.finished_product_id, p_tenant_id, v_unit, v_order.qty_produced, v_order.qty_produced,
     current_date, current_date, 'Manufactured');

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
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure(v_fn)) IS DISTINCT FROM '6f57bd910b4cdae15e6869403aaddf43' THEN
    RAISE EXCEPTION 'undo of 20270306: complete_production_order did not come out as expected; nothing changed';
  END IF;
  IF (SELECT concat_ws('|', proowner, proacl, provolatile, prosecdef, proconfig, pg_get_function_arguments(oid))
        FROM pg_proc WHERE oid = to_regprocedure(v_fn)) IS DISTINCT FROM v_meta
     OR (SELECT count(*) FROM pg_proc WHERE proname = 'complete_production_order' AND pronamespace = 'public'::regnamespace) <> 1 THEN
    RAISE EXCEPTION 'undo of 20270306: owner, grants, settings or signature changed; nothing changed';
  END IF;
  IF (SELECT position('stock_rows_in_one_order (20270272)' IN prosrc) > 0 FROM pg_proc WHERE proname = 'void_sale' AND pronamespace = 'public'::regnamespace) THEN
    EXECUTE replace(pg_get_functiondef(to_regprocedure(v_fn)), $was$          v_mat.qty_consumed, v_avail));
    END IF;
  END LOOP;

$was$, $new$          v_mat.qty_consumed, v_avail));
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

$new$);
    v_want := '8a031dbb7a2b3df8e94132f184ab6d00';
  END IF;
  IF (SELECT position('same_document_waits (20270274)' IN prosrc) > 0 FROM pg_proc WHERE proname = 'void_sale' AND pronamespace = 'public'::regnamespace) THEN
    EXECUTE replace(pg_get_functiondef(to_regprocedure(v_fn)), $was$   WHERE id = p_order_id AND tenant_id = p_tenant_id;
$was$, $new$   WHERE id = p_order_id AND tenant_id = p_tenant_id
   FOR UPDATE;   -- same_document_waits (20270274): a second call waits, then finds it completed
$new$);
    v_want := '959b20d7e3d8ddc1d07105e2127122f3';
  END IF;
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure(v_fn)) IS DISTINCT FROM v_want THEN
    RAISE EXCEPTION 'undo of 20270306: the parts of 20270272 and 20270274 did not go back; nothing changed';
  END IF;
END
$patch$;

DO $patch$
DECLARE
  v_fn   text := 'public.set_production_order_qty(uuid,uuid,numeric)';
  v_md5  text;
  v_meta text;
BEGIN
  SELECT md5(prosrc), concat_ws('|', proowner, proacl, provolatile, prosecdef, proconfig, pg_get_function_arguments(oid))
    INTO v_md5, v_meta FROM pg_proc WHERE oid = to_regprocedure(v_fn);
  IF v_md5 IS NULL OR v_md5 NOT IN ('10d2d89cf9bf175da377824739956466') THEN
    RAISE EXCEPTION 'undo of 20270306: set_production_order_qty is not the body this was written against (md5 %); nothing changed', v_md5;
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

  FOR v_mat IN
    SELECT m.id, m.raw_product_id, m.qty_consumed
      FROM public.production_order_materials m
     WHERE m.production_order_id = p_order_id AND m.tenant_id = p_tenant_id
       AND m.deleted_at IS NULL
     FOR UPDATE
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

    IF v_new IS NOT NULL AND v_new IS DISTINCT FROM v_mat.qty_consumed THEN
      UPDATE public.production_order_materials
         SET qty_consumed = v_new
       WHERE id = v_mat.id;
      v_changed := v_changed + 1;
    END IF;
  END LOOP;

  UPDATE public.production_orders
     SET qty_produced = p_qty
   WHERE id = p_order_id;

  RETURN jsonb_build_object('success', true, 'qty', p_qty, 'materials_rescaled', v_changed);
END;
$function$;
$def$;
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure(v_fn)) IS DISTINCT FROM '5cca97d5863f79edd3519f3a747a7eb8'
     OR (SELECT concat_ws('|', proowner, proacl, provolatile, prosecdef, proconfig, pg_get_function_arguments(oid))
           FROM pg_proc WHERE oid = to_regprocedure(v_fn)) IS DISTINCT FROM v_meta
     OR (SELECT count(*) FROM pg_proc WHERE proname = 'set_production_order_qty' AND pronamespace = 'public'::regnamespace) <> 1 THEN
    RAISE EXCEPTION 'undo of 20270306: set_production_order_qty did not come out as expected; nothing changed';
  END IF;
END
$patch$;

NOTIFY pgrst, 'reload schema';
