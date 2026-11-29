-- Stock path parity: dev catches up with production
-- ============================================================================
--
-- bulk_add_products (next migration) creates opening stock the same way a
-- single product does: adjust_inventory_atomic writes the inventory_balances
-- row and the cost batch, recompute_product_cost owns costPrice, and
-- trg_sync_product_stock copies the balances onto products.stock.
--
-- Dev had drifted from production on exactly that path (catalog compared on
-- 28 Nov 2026, md5 of pg_get_functiondef, production read-only):
--
--   adjust_inventory_atomic   dev had no tenant guard; prod refuses a tenant
--                             that is not the caller's
--   inventory_balances        dev had NO trg_sync_product_stock, so
--                             products.stock never followed the balances
--   product_batches           dev still had trg_sync_stock
--                             (sync_product_stock_from_batches), which prod
--                             dropped: a second writer of products.stock and
--                             of the balance quantity
--   set_updated_at triggers   prod has them on products, inventory_balances
--                             and product_batches; dev had none
--
-- Everything below is production's own definition, copied from its catalog.
-- In production every statement is a no-op equivalent (same body, same
-- triggers), so this file is safe to apply there too.
-- recompute_product_cost, sync_product_stock_sum, resolve_adjustment_cost,
-- current_tenant_id and is_global_admin already matched (whitespace only).
-- No new trigger function is added, so no app.restoring guard is needed here;
-- sync_product_stock_sum already carries it.

CREATE OR REPLACE FUNCTION public.adjust_inventory_atomic(p_product_id text, p_location_id uuid, p_amount numeric, p_reason text, p_user_id text DEFAULT 'system'::text, p_tenant_id uuid DEFAULT NULL::uuid, p_movement_type text DEFAULT NULL::text, p_reference_id text DEFAULT NULL::text, p_reference_type text DEFAULT NULL::text, p_consume_batches boolean DEFAULT false, p_unit_cost numeric DEFAULT NULL::numeric)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
DECLARE
    v_actual_location_id uuid := p_location_id;
    v_main_warehouse_id  uuid := '00000000-0000-0000-0000-000000000001';
    v_loc_type           text;
    v_vehicle_id         text;
    v_qty_after          numeric;
    v_movement_type      text;
    v_remaining          numeric;
    v_batch              record;
    v_take               numeric;
    v_cost               numeric := p_unit_cost;
    v_basis              text    := 'ESTIMATED';
BEGIN
  IF p_tenant_id <> public.current_tenant_id() AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Access denied';
  END IF;

    IF v_actual_location_id IS NULL THEN
        SELECT id INTO v_actual_location_id
        FROM public.inventory_locations
        WHERE tenant_id = p_tenant_id AND type = 'WAREHOUSE'
        LIMIT 1;
        IF v_actual_location_id IS NULL THEN
            v_actual_location_id := v_main_warehouse_id;
        END IF;
    END IF;

    SELECT type, reference_id INTO v_loc_type, v_vehicle_id
    FROM public.inventory_locations
    WHERE id = v_actual_location_id;

    INSERT INTO public.inventory_balances (product_id, location_id, quantity, tenant_id)
    VALUES (p_product_id, v_actual_location_id, p_amount, p_tenant_id)
    ON CONFLICT (product_id, location_id)
    DO UPDATE SET
        quantity   = GREATEST(0, public.inventory_balances.quantity + EXCLUDED.quantity),
        updated_at = NOW()
    RETURNING quantity INTO v_qty_after;

    INSERT INTO public.movement_log (id, product_id, type, quantity, reason, user_id, tenant_id, date)
    VALUES (
        'LOG-' || floor(extract(epoch from now())) || '-' || substr(md5(random()::text), 1, 5),
        p_product_id,
        CASE WHEN p_amount >= 0 THEN 'IN' ELSE 'OUT' END,
        ABS(p_amount), p_reason, p_user_id, p_tenant_id, NOW()
    );

    -- Resolve a cost when the caller did not supply one.
    --
    -- Gated on p_consume_batches, which is the existing marker for "this is a
    -- real inventory correction, keep the batch books in step". Only the two
    -- manual-adjustment call sites set it. Every transfer — van load, van
    -- unload, dispatch, recipe deduction, rollbacks — leaves it false, and
    -- those must NOT mint batches: their stock already has batches sitting at
    -- the warehouse that were never consumed when it moved, so creating more on
    -- the way back would double-count inventory value. Van unload alone is
    -- 3,322 units on the affected products.
    IF p_consume_batches AND p_amount > 0 AND v_cost IS NULL THEN
        SELECT r.unit_cost, r.basis INTO v_cost, v_basis
        FROM public.resolve_adjustment_cost(p_tenant_id, p_product_id, CURRENT_DATE) r;
    ELSIF v_cost IS NOT NULL THEN
        -- Typed by hand at the till: accurate or not, no bill supports it.
        v_basis := 'ESTIMATED';
    END IF;

    IF p_amount > 0 AND v_cost IS NOT NULL AND v_cost > 0 THEN
        INSERT INTO public.product_batches
            (product_id, tenant_id, unit_cost, qty_received, qty_remaining, received_date,
             note, origin, cost_basis)
        VALUES
            (p_product_id, p_tenant_id, ROUND(v_cost, 4), p_amount, p_amount, CURRENT_DATE,
             COALESCE(NULLIF(p_reason, ''), 'Manual stock add'), 'ADJUSTMENT', v_basis);
        PERFORM public.recompute_product_cost(p_tenant_id, p_product_id);
    END IF;

    IF p_consume_batches AND p_amount < 0 THEN
        v_remaining := ABS(p_amount);
        FOR v_batch IN
            SELECT id, qty_remaining FROM public.product_batches
            WHERE tenant_id = p_tenant_id AND product_id = p_product_id
              AND deleted_at IS NULL AND qty_remaining > 0
            ORDER BY expiry_date ASC NULLS LAST, received_date ASC NULLS LAST, created_at ASC
        LOOP
            EXIT WHEN v_remaining <= 0;
            v_take := LEAST(v_batch.qty_remaining, v_remaining);
            UPDATE public.product_batches
               SET qty_remaining = qty_remaining - v_take, updated_at = NOW()
             WHERE id = v_batch.id;
            v_remaining := v_remaining - v_take;
        END LOOP;
    END IF;

    IF v_loc_type = 'VEHICLE' AND v_vehicle_id IS NOT NULL THEN
        v_movement_type := COALESCE(
            p_movement_type,
            CASE
                WHEN p_reason ILIKE '%van load%' OR p_reason ILIKE '%dispatch%' THEN 'LOAD'
                WHEN p_reason ILIKE '%van sale%' OR p_reason ILIKE '%sale%'     THEN 'SALE'
                WHEN p_reason ILIKE '%return%'                                  THEN 'RETURN'
                WHEN p_reason ILIKE '%damage%'                                  THEN 'DAMAGE'
                WHEN p_reason ILIKE '%top%up%' OR p_reason ILIKE '%topup%'      THEN 'TOPUP'
                WHEN p_reason ILIKE '%unload%' OR p_reason ILIKE '%reconcile%'  THEN 'UNLOAD'
                WHEN p_amount >= 0                                              THEN 'LOAD'
                ELSE                                                             'SALE'
            END
        );

        INSERT INTO public.vehicle_stock_movements (
            tenant_id, vehicle_id, product_id, movement_type, qty_delta, qty_after,
            reference_id, reference_type, notes, recorded_by
        ) VALUES (
            p_tenant_id, v_vehicle_id, p_product_id, v_movement_type, p_amount, v_qty_after,
            p_reference_id, p_reference_type, p_reason, p_user_id
        );
    END IF;
END;
$function$;

-- One writer of products.stock: the balances, through sync_product_stock_sum.
DROP TRIGGER IF EXISTS trg_sync_stock ON public.product_batches;

DROP TRIGGER IF EXISTS trg_sync_product_stock ON public.inventory_balances;
CREATE TRIGGER trg_sync_product_stock
  AFTER INSERT OR DELETE OR UPDATE ON public.inventory_balances
  FOR EACH ROW EXECUTE FUNCTION public.sync_product_stock_sum();

DROP TRIGGER IF EXISTS trg_set_updated_at ON public.products;
CREATE TRIGGER trg_set_updated_at BEFORE UPDATE ON public.products
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();
DROP TRIGGER IF EXISTS trg_set_updated_at ON public.inventory_balances;
CREATE TRIGGER trg_set_updated_at BEFORE UPDATE ON public.inventory_balances
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();
DROP TRIGGER IF EXISTS trg_set_updated_at ON public.product_batches;
CREATE TRIGGER trg_set_updated_at BEFORE UPDATE ON public.product_batches
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();
