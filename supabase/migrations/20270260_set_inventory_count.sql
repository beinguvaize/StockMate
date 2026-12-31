-- ============================================================================
-- set_inventory_count: set a product's stock to a counted figure
-- ============================================================================
--
-- "Set to 70" is sent today as a difference (70 less the figure the screen
-- read), which adjust_inventory_atomic adds. A sale between that read and the
-- save shifts the result; and a product with no inventory_balances row starts
-- at 0 there, so 50 shown and "Set to 70" (+20) leaves 20.
--
-- Here the server is given the COUNT and works out the difference itself,
-- under a lock on the product's balance rows. A sale waits for the count or
-- the count waits for the sale; either way the count is the figure at the
-- moment it is saved.
--
-- The rules:
--   * No location given: the count is the shop's whole stock of the product
--     (what products.stock and the stock screen show) and the difference goes
--     to the oldest warehouse, where process_sale takes from. If other places
--     (vans, a second warehouse) alone hold more than the count, it is
--     refused (COUNT_BELOW_OTHER_PLACES) rather than stopping at 0 with a
--     total that is not the count.
--   * A location given: the count is that place's stock; the others are left.
--     Not before the main store when the product has no balance row and shows
--     stock (COUNT_MAIN_STORE_FIRST): those units are taken to be in the main
--     store, so counting a van first would add them a second time.
--   * No balance row anywhere: the shop's figure is products.stock, so the
--     oldest warehouse's row is first opened with it, as the 20260416/20260417
--     backfills did. No movement and no batch for it: those units were already
--     shown, nothing moved. 50 shown and 70 counted is then +20, not +70. A
--     sale that got there first has already opened the row (at 0, the existing
--     behaviour, not changed here); the count still ends at the count.
--   * Rows exist: their sum is the figure, even where products.stock had
--     drifted from it; products.stock is brought in line by its own trigger.
--   * The difference is applied by adjust_inventory_atomic itself with
--     p_consume_batches, the way the stock screen calls it: same balance
--     write, movement, cost batch or batch use, and recompute_product_cost
--     stays the only writer of costPrice. No cost rule is written here.
--     On a van the movement is ADJUSTMENT (by the sign alone it would be
--     called LOAD or SALE).
--   * No difference: no movement and no batch. A quantity is double precision
--     and can be a hair off (45.4999999999998), so a difference is taken to 6
--     places, and the counted row is then set to the exact figure under the
--     same lock: the shop's total is the count, not the count and a hair.
--   * p_op_id is required (new function, no older caller): a resend answers
--     duplicate with the present stock and changes nothing, so it cannot undo
--     a sale made since. The id is kept with the product and the place, so one
--     id for a whole stocktake does not make the second product a resend.
--
-- A count is true when it is taken: a caller must not keep it in an offline
-- queue and send it later, it would wipe out the sales made in between.
--
-- New function; nothing calls it yet. Stops if the name is already taken by
-- something else. Undo: supabase/tests/set_inventory_count_undo.sql.
-- ============================================================================

SET LOCAL lock_timeout = '10s';

DO $pre$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_proc WHERE proname = 'set_inventory_count' AND pronamespace = 'public'::regnamespace
              AND (pg_get_function_identity_arguments(oid) <> 'p_tenant_id uuid, p_product_id text, p_count numeric, p_reason text, p_op_id text, p_location_id uuid, p_unit_cost numeric'
                   OR md5(prosrc) <> '3a863f76486fe3d2b5918283354b75eb')) THEN
    RAISE EXCEPTION 'set_inventory_count already exists and is not this one: read it before applying';
  END IF;
  IF (SELECT array_agg(md5(prosrc)) FROM pg_proc WHERE proname = 'adjust_inventory_atomic' AND pronamespace = 'public'::regnamespace)
     IS DISTINCT FROM ARRAY['603a93e007941efeb32a435981d6771d'] THEN
    RAISE EXCEPTION 'adjust_inventory_atomic is not the one version this was written on (20270105 with 20270141): re-read it before applying';
  END IF;
END
$pre$;

CREATE OR REPLACE FUNCTION public.set_inventory_count(
  p_tenant_id uuid, p_product_id text, p_count numeric, p_reason text, p_op_id text,
  p_location_id uuid DEFAULT NULL::uuid, p_unit_cost numeric DEFAULT NULL::numeric)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_name   text;
  v_type   text;
  v_count  numeric := ROUND(p_count, 6);
  v_place  uuid := p_location_id;
  v_wh     uuid;
  v_total  numeric;
  v_here   numeric;
  v_before numeric;
  v_diff   numeric;
  v_exact  numeric;
  v_stock  numeric;
BEGIN
  IF NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Access denied' USING ERRCODE = '42501';
  END IF;
  -- 'Infinity' and 'NaN' both sort at or above Infinity
  IF p_count IS NULL OR p_count < 0 OR p_count >= 'Infinity'::numeric THEN
    RAISE EXCEPTION USING ERRCODE = '22023', HINT = 'COUNT_INVALID',
      MESSAGE = 'The counted stock must be 0 or more. Nothing was changed.';
  END IF;
  IF COALESCE(trim(p_op_id), '') = '' THEN
    RAISE EXCEPTION USING ERRCODE = '22023', HINT = 'OP_ID_MISSING',
      MESSAGE = 'A stock count needs an id, so that sending it twice counts once. Nothing was changed.';
  END IF;
  SELECT name, upper(COALESCE(product_type, 'STANDARD')), stock INTO v_name, v_type, v_stock
    FROM public.products WHERE id = p_product_id AND tenant_id = p_tenant_id AND deleted_at IS NULL;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '22023', HINT = 'PRODUCT_NOT_FOUND',
      MESSAGE = 'That product is not in this shop. Nothing was changed.';
  END IF;
  IF v_type = 'SERVICE' THEN
    RAISE EXCEPTION USING ERRCODE = '22023', HINT = 'SERVICE_HAS_NO_STOCK',
      MESSAGE = COALESCE(v_name, p_product_id) || ' is a service and has no stock to count.';
  END IF;
  IF p_location_id IS NOT NULL AND NOT EXISTS (
       SELECT 1 FROM public.inventory_locations WHERE id = p_location_id AND tenant_id = p_tenant_id) THEN
    RAISE EXCEPTION USING ERRCODE = '22023', HINT = 'LOCATION_NOT_FOUND',
      MESSAGE = 'That stock location is not in this shop. Nothing was changed.';
  END IF;

  -- Resend guard: a refusal below rolls the claim back with everything else.
  INSERT INTO public.processed_ops (fn, op_id, tenant_id)
  VALUES ('set_inventory_count', concat_ws(':', p_tenant_id, p_op_id, p_product_id, p_location_id), p_tenant_id)
  ON CONFLICT DO NOTHING;
  IF NOT FOUND THEN
    SELECT stock INTO v_stock FROM public.products WHERE id = p_product_id AND tenant_id = p_tenant_id;
    RETURN jsonb_build_object('duplicate', true, 'stock', v_stock);
  END IF;

  -- The oldest warehouse, made when there is none: process_sale's own rule.
  SELECT id INTO v_wh FROM public.inventory_locations
   WHERE tenant_id = p_tenant_id AND type = 'WAREHOUSE'
   ORDER BY created_at ASC NULLS LAST LIMIT 1;
  IF v_wh IS NULL THEN
    INSERT INTO public.inventory_locations (id, tenant_id, name, type)
    VALUES (gen_random_uuid(), p_tenant_id, 'Main Warehouse', 'WAREHOUSE')
    RETURNING id INTO v_wh;
  END IF;
  v_place := COALESCE(p_location_id, v_wh);
  IF v_place <> v_wh AND v_stock > 0 AND NOT EXISTS (
       SELECT 1 FROM public.inventory_balances WHERE product_id = p_product_id AND tenant_id = p_tenant_id) THEN
    RAISE EXCEPTION USING ERRCODE = '22023', HINT = 'COUNT_MAIN_STORE_FIRST',
      MESSAGE = COALESCE(v_name, p_product_id) || ' has not been counted anywhere yet. Count the main store first, then the other places. Nothing was changed.';
  END IF;

  -- No row anywhere: open the warehouse's with the figure the shop sees.
  INSERT INTO public.inventory_balances (location_id, product_id, quantity, tenant_id)
  SELECT v_wh, p.id, GREATEST(0, COALESCE(p.stock, 0)), p_tenant_id
    FROM public.products p
   WHERE p.id = p_product_id AND p.tenant_id = p_tenant_id
     AND NOT EXISTS (SELECT 1 FROM public.inventory_balances b
                      WHERE b.product_id = p_product_id AND b.tenant_id = p_tenant_id)
  ON CONFLICT DO NOTHING;
  -- The place being counted always has a row, so there is one to lock.
  INSERT INTO public.inventory_balances (location_id, product_id, quantity, tenant_id)
  VALUES (v_place, p_product_id, 0, p_tenant_id)
  ON CONFLICT DO NOTHING;

  -- Balance rows only, never the product row: a sale takes the balance first
  -- and the product (through the trigger) second. The counted place first,
  -- the order a van load out of the warehouse takes them in.
  PERFORM 1 FROM public.inventory_balances
    WHERE tenant_id = p_tenant_id AND product_id = p_product_id AND location_id = v_place FOR UPDATE;
  PERFORM 1 FROM public.inventory_balances
    WHERE tenant_id = p_tenant_id AND product_id = p_product_id ORDER BY id FOR UPDATE;

  -- Every row, as trg_sync_product_stock adds them up. numeric before the
  -- sum: quantity is double precision.
  SELECT COALESCE(SUM(quantity::numeric), 0), COALESCE(SUM(quantity::numeric) FILTER (WHERE location_id = v_place), 0)
    INTO v_total, v_here
    FROM public.inventory_balances WHERE tenant_id = p_tenant_id AND product_id = p_product_id;
  v_before := ROUND(CASE WHEN p_location_id IS NULL THEN v_total ELSE v_here END, 6);
  v_diff   := v_count - v_before;
  -- What the counted row must hold for the count to be exactly the figure.
  v_exact  := CASE WHEN p_location_id IS NULL THEN v_count - (v_total - v_here) ELSE v_count END;

  -- adjust_inventory_atomic would stop at 0 here and leave another total.
  IF ROUND(v_exact, 6) < 0 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', HINT = 'COUNT_BELOW_OTHER_PLACES',
      MESSAGE = 'Other places (a van or another warehouse) hold ' || trim_scale(ROUND(v_total - v_here, 6)) || ' of '
             || COALESCE(v_name, p_product_id) || ', so the shop''s total cannot be set to ' || trim_scale(v_count)
             || '. Count each place on its own. Nothing was changed.';
  END IF;
  v_exact := GREATEST(0, v_exact);

  IF v_diff <> 0 THEN
    PERFORM public.adjust_inventory_atomic(
      p_product_id, v_place, v_diff, COALESCE(NULLIF(trim(p_reason), ''), 'Stock count'),
      COALESCE((auth.uid())::text, 'system'), p_tenant_id, 'ADJUSTMENT', p_op_id, 'STOCK_COUNT', true,
      CASE WHEN v_diff > 0 AND p_unit_cost > 0 THEN p_unit_cost END);
  END IF;

  -- Takes off the hair, and lets the trigger put a drifted products.stock right.
  UPDATE public.inventory_balances b SET quantity = v_exact, updated_at = now()
    FROM public.products p
   WHERE b.tenant_id = p_tenant_id AND b.product_id = p_product_id AND b.location_id = v_place
     AND p.id = p_product_id AND p.tenant_id = p_tenant_id
     AND (b.quantity IS DISTINCT FROM v_exact::double precision OR p.stock IS DISTINCT FROM (
           SELECT SUM(x.quantity)::numeric FROM public.inventory_balances x
            WHERE x.product_id = p_product_id AND x.tenant_id = p_tenant_id));
  SELECT stock INTO v_stock FROM public.products WHERE id = p_product_id AND tenant_id = p_tenant_id;

  RETURN jsonb_build_object('duplicate', false, 'before', v_before, 'difference', v_diff,
                            'location_id', v_place, 'stock', v_stock);
END;
$function$;

COMMENT ON FUNCTION public.set_inventory_count(uuid, text, numeric, text, text, uuid, numeric) IS
  'Set a product''s stock to a counted figure (20270260): the difference is worked out here under a lock and applied by '
  'adjust_inventory_atomic. No location: the shop''s total, difference to the oldest warehouse. Never send one from an offline queue.';

REVOKE ALL ON FUNCTION public.set_inventory_count(uuid, text, numeric, text, text, uuid, numeric) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.set_inventory_count(uuid, text, numeric, text, text, uuid, numeric) TO authenticated, service_role;

DO $post$
BEGIN
  IF (SELECT array_agg(md5(prosrc)) FROM pg_proc WHERE proname = 'set_inventory_count' AND pronamespace = 'public'::regnamespace)
     IS DISTINCT FROM ARRAY['3a863f76486fe3d2b5918283354b75eb'] THEN
    RAISE EXCEPTION 'set_inventory_count: not the body this file holds, or more than one version';
  END IF;
  IF has_function_privilege('anon', 'public.set_inventory_count(uuid,text,numeric,text,text,uuid,numeric)', 'EXECUTE') THEN
    RAISE EXCEPTION 'set_inventory_count: a signed-out caller can run it';
  END IF;
END
$post$;

NOTIFY pgrst, 'reload schema';
