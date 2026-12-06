-- adjust_inventory_atomic: a resent adjustment is applied once
-- ============================================================================
--
-- The fault (captured production text, md5 3a5338105fda0b611e47ad363474020b,
-- fixture adjust-05-FAULT-resend-applies-twice):
--
--   The function takes no id. A retry after a dropped response, a second tab
--   flushing the same outbox, or the phone's Retry on an "Unconfirmed" job
--   sends the same adjustment again, and it is applied again: stock, the
--   movement log, a cost batch for a priced add, FIFO consumption for a
--   reduction, and the van movement row.
--
-- The fix:
--
--   * New optional last parameter p_op_id text DEFAULT NULL, guarded by
--     processed_ops exactly like settle_client_payment: the first call claims
--     ('adjust_inventory_atomic', '<tenant>:<op id>'), a resend returns
--     without writing anything. The function still returns void.
--   * Without p_op_id (every web, desktop, phone and offline-queue call made
--     before this ships, and process_purchase's own positional call) the
--     function behaves exactly as before. No caller sends a value the server
--     could key on today (p_reference_id is shared by every line of a van
--     load, and manual adjustments send none), so those calls stay
--     unprotected until the caller sends an op id.
--   * The body is otherwise the captured text unchanged, including SECURITY
--     DEFINER with no search_path setting, as production has it.
--
-- Signature: adding a parameter makes a new overload, so the old 11-argument
-- signature is dropped in this same migration (house rule). Positional and
-- named calls with the old arguments resolve to the new function through the
-- defaults. Grants and owner are copied from the old function and asserted.
--
-- Safety: aborts unless the live definition is byte-for-byte the captured one.

DO $chk$
DECLARE
  v_md5 text;
BEGIN
  SELECT md5(pg_get_functiondef(p.oid)) INTO v_md5
    FROM pg_proc p
   WHERE p.oid = 'public.adjust_inventory_atomic(text,uuid,numeric,text,text,uuid,text,text,text,boolean,numeric)'::regprocedure;
  IF v_md5 IS DISTINCT FROM '3a5338105fda0b611e47ad363474020b' THEN
    RAISE EXCEPTION 'adjust_inventory_atomic is not the captured definition (md5 %): re-capture and re-test before applying', v_md5;
  END IF;
  IF (SELECT count(*) FROM pg_proc
       WHERE proname = 'adjust_inventory_atomic' AND pronamespace = 'public'::regnamespace) <> 1 THEN
    RAISE EXCEPTION 'adjust_inventory_atomic has more than one signature: resolve that first';
  END IF;
END
$chk$;

CREATE TEMP TABLE _keep_adjust_inventory_atomic AS
SELECT p.proacl, pg_get_userbyid(p.proowner) AS owner
  FROM pg_proc p
 WHERE p.oid = 'public.adjust_inventory_atomic(text,uuid,numeric,text,text,uuid,text,text,text,boolean,numeric)'::regprocedure;

DROP FUNCTION public.adjust_inventory_atomic(text, uuid, numeric, text, text, uuid, text, text, text, boolean, numeric);

CREATE FUNCTION public.adjust_inventory_atomic(p_product_id text, p_location_id uuid, p_amount numeric, p_reason text, p_user_id text DEFAULT 'system'::text, p_tenant_id uuid DEFAULT NULL::uuid, p_movement_type text DEFAULT NULL::text, p_reference_id text DEFAULT NULL::text, p_reference_type text DEFAULT NULL::text, p_consume_batches boolean DEFAULT false, p_unit_cost numeric DEFAULT NULL::numeric, p_op_id text DEFAULT NULL::text)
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

  -- Resend guard (20270105). One op id per adjustment the user made: the
  -- first call claims it, a retry or an outbox replay of the same id changes
  -- nothing. A call that fails rolls its claim back with everything else.
  -- Without p_op_id the call is applied as before.
  IF p_op_id IS NOT NULL THEN
    INSERT INTO public.processed_ops (fn, op_id, tenant_id)
    VALUES ('adjust_inventory_atomic', COALESCE(p_tenant_id::text, '') || ':' || p_op_id, p_tenant_id)
    ON CONFLICT DO NOTHING;
    IF NOT FOUND THEN
      RETURN;
    END IF;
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

-- Same owner and the same grants as the function it replaces, read from this
-- database rather than typed, then asserted equal.
DO $acl$
DECLARE
  k   record;
  g   record;
  fn  constant text := 'public.adjust_inventory_atomic(text,uuid,numeric,text,text,uuid,text,text,text,boolean,numeric,text)';
BEGIN
  SELECT * INTO k FROM _keep_adjust_inventory_atomic;
  EXECUTE format('ALTER FUNCTION %s OWNER TO %I', fn, k.owner);
  EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC', fn);
  FOR g IN SELECT DISTINCT a.grantee FROM pg_proc p, aclexplode(p.proacl) a
            WHERE p.oid = fn::regprocedure AND a.grantee <> 0 AND a.grantee <> p.proowner LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM %I', fn, pg_get_userbyid(g.grantee));
  END LOOP;
  IF k.proacl IS NULL THEN
    EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO PUBLIC', fn);   -- the built-in default
  ELSE
    FOR g IN SELECT * FROM aclexplode(k.proacl) a
              WHERE a.privilege_type = 'EXECUTE' AND a.grantee <> (SELECT oid FROM pg_roles WHERE rolname = k.owner) LOOP
      EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO %s%s', fn,
                     CASE WHEN g.grantee = 0 THEN 'PUBLIC' ELSE quote_ident(pg_get_userbyid(g.grantee)) END,
                     CASE WHEN g.is_grantable THEN ' WITH GRANT OPTION' ELSE '' END);
    END LOOP;
  END IF;
  IF EXISTS (
    (SELECT a.grantee, a.privilege_type, a.is_grantable
       FROM aclexplode(COALESCE(k.proacl, acldefault('f', (SELECT oid FROM pg_roles WHERE rolname = k.owner)))) a)
    EXCEPT
    (SELECT a.grantee, a.privilege_type, a.is_grantable
       FROM pg_proc p, aclexplode(COALESCE(p.proacl, acldefault('f', p.proowner))) a WHERE p.oid = fn::regprocedure)
  ) OR EXISTS (
    (SELECT a.grantee, a.privilege_type, a.is_grantable
       FROM pg_proc p, aclexplode(COALESCE(p.proacl, acldefault('f', p.proowner))) a WHERE p.oid = fn::regprocedure)
    EXCEPT
    (SELECT a.grantee, a.privilege_type, a.is_grantable
       FROM aclexplode(COALESCE(k.proacl, acldefault('f', (SELECT oid FROM pg_roles WHERE rolname = k.owner)))) a)
  ) THEN
    RAISE EXCEPTION 'adjust_inventory_atomic: grants differ from the replaced function';
  END IF;
  IF (SELECT count(*) FROM pg_proc
       WHERE proname = 'adjust_inventory_atomic' AND pronamespace = 'public'::regnamespace) <> 1 THEN
    RAISE EXCEPTION 'adjust_inventory_atomic: more than one signature after the change';
  END IF;
END
$acl$;

DROP TABLE _keep_adjust_inventory_atomic;

NOTIFY pgrst, 'reload schema';
