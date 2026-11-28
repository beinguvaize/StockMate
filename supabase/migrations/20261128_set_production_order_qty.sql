-- Editing a draft build's planned quantity did not rescale its materials.
--
-- complete_production_order consumes the stored production_order_materials
-- .qty_consumed rows; it never looks at the bill of materials. The web saved
-- those rows once, at create, for the planned quantity, and "Edit quantity"
-- only rewrote production_orders.qty_produced. A build planned at 10 and
-- edited to 4 therefore still took 10 builds' worth of raw material out of
-- stock (and costed them into the 4 units).
--
-- set_production_order_qty changes the planned quantity and rescales the
-- stored rows in the same transaction, on the server:
--   * a material that is on the order's bill of materials gets
--       component quantity x conversion factor (SECONDARY unit) x qty / output_qty,
--     rounded to 3 places -- the same formula the web used at create
--     (src/lib/manufacturingView.js buildMaterials);
--   * a material that is not on the BOM (added by hand, or the order has no
--     BOM, or the BOM was deleted) is scaled by new qty / old qty.
-- Materials the user removed at create are not added back.
--
-- Only quantities change. How cost is derived is untouched: cost is still set
-- by complete_production_order from the materials it consumes.
--
-- This is for the PLANNED quantity on a draft. Recording a smaller ACTUAL
-- yield at completion (wastage) deliberately keeps the planned materials and
-- still uses the plain qty_produced update.
--
-- VOLATILE, SECURITY DEFINER, search_path pinned, tenant guard as the other
-- client-facing RPCs; executable by authenticated and service_role only.
-- Not a trigger, so the app.restoring guard does not apply.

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
  IF p_tenant_id <> public.current_tenant_id() AND NOT public.is_global_admin() THEN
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

REVOKE ALL ON FUNCTION public.set_production_order_qty(uuid, uuid, numeric) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.set_production_order_qty(uuid, uuid, numeric) FROM anon;
GRANT EXECUTE ON FUNCTION public.set_production_order_qty(uuid, uuid, numeric) TO authenticated, service_role;
