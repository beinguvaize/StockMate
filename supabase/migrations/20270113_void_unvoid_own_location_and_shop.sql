-- void_sale / unvoid_sale: stock goes back to (and comes again from) the sale's
-- own location, and only the sale's own shop may call them
-- ============================================================================
--
-- Fault 8 (captured production text: void_sale md5 2e3b2a2e..., unvoid_sale
-- md5 ac6be41b...). Both move stock at the tenant's OLDEST WAREHOUSE whatever
-- the sale's location, so voiding a van sale or a sale from a second shop
-- location puts the units in the wrong place (fixture void-01-RECORDED), and
-- unvoiding takes them from the wrong place. process_sale stores the location
-- it took the stock from in sales.location_id; both now use it, and fall back
-- to the oldest warehouse only for a sale saved without one (as before).
--
-- Tenant check. Neither function checks the caller: they look the sale up by
-- id alone. On production (catalog read 2026-12-06) both are SECURITY
-- DEFINER and executable by PUBLIC and anon, so anyone holding the apps'
-- public key, signed in or not, could void or unvoid any shop's sale by id
-- (stock moves, the sale is hidden, or marked PAID). A request made as anon
-- or authenticated is now refused unless the sale belongs to the caller's
-- shop (current_tenant_id()) or the caller is a platform admin; calls with no
-- request role (owner, jobs, the SQL editor) are unaffected. EXECUTE is also
-- revoked from PUBLIC and anon; authenticated and service_role keep it. The only caller is the phone app (void on a UPI
-- payment not received, unvoid on a retried one), always signed in.
--
-- Not changed: batches, client balances, appointments, the sale's status
-- fields, attributes (unvoid_sale keeps having no search_path setting, as
-- on production). Faults 10 and 13 follow in 20270115 and 20270116.
-- Aborts unless both live bodies are the captured ones.

DO $chk$
BEGIN
  IF md5(pg_get_functiondef('public.void_sale(text,text,uuid)'::regprocedure)) IS DISTINCT FROM '2e3b2a2ee717e0f33d3db62120848fbe'
     OR md5(pg_get_functiondef('public.unvoid_sale(text,numeric,uuid)'::regprocedure)) IS DISTINCT FROM 'ac6be41bad9707bdc75eafb83439ef20' THEN
    RAISE EXCEPTION 'void_sale or unvoid_sale is not the captured definition: re-capture and re-test before applying';
  END IF;
END
$chk$;

CREATE OR REPLACE FUNCTION public.void_sale(p_id text, p_reason text DEFAULT NULL::text, p_user_id uuid DEFAULT NULL::uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- void_unvoid_own_location_and_shop (20270113)
DECLARE v_sale RECORD; v_consumption RECORD; item RECORD; v_location UUID;
BEGIN
  SELECT * INTO v_sale FROM public.sales WHERE id = p_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Sale % not found', p_id; END IF;
  -- A signed-in or anonymous caller may void only a bill of their own shop
  -- (platform admins excepted); anyone with the app's public key could call
  -- this before (20270113). auth.role() is NULL for the owner and for calls
  -- with no request (jobs, the SQL editor), which are unaffected. Same guard
  -- as PR 258's void_sale, so the two agree whichever lands first.
  IF COALESCE(auth.role(), '') IN ('anon', 'authenticated')
     AND v_sale.tenant_id IS DISTINCT FROM public.current_tenant_id()
     AND NOT COALESCE(public.is_global_admin(), false) THEN
    RAISE EXCEPTION 'Access denied';
  END IF;
  IF v_sale.voided_at IS NOT NULL THEN RETURN; END IF;

  -- The location the sale took its stock from (process_sale stores it); the
  -- oldest warehouse only for a sale saved without one, as before (20270113).
  v_location := v_sale.location_id;
  IF v_location IS NULL THEN
    SELECT id INTO v_location FROM public.inventory_locations
     WHERE tenant_id = v_sale.tenant_id AND type = 'WAREHOUSE'
     ORDER BY created_at ASC NULLS LAST LIMIT 1;
  END IF;

  FOR v_consumption IN SELECT * FROM public.sale_batch_consumption WHERE sale_id = p_id LOOP
    UPDATE public.product_batches
       SET qty_remaining = qty_remaining + v_consumption.qty_taken, updated_at = NOW()
     WHERE id = v_consumption.batch_id;
  END LOOP;
  DELETE FROM public.sale_batch_consumption WHERE sale_id = p_id;

  -- Phase 5a: lines from sale_items, not the blob. product_name is the
  -- snapshot taken when the bill was issued, so the movement log records the
  -- name the customer saw even if the product has since been renamed.
  FOR item IN
    SELECT si.product_id AS pid, COALESCE(si.quantity, 0) AS qty, si.product_name AS name
      FROM public.sale_items si
     WHERE si.sale_id = p_id AND si.deleted_at IS NULL
     ORDER BY si.line_no
  LOOP
    -- A line whose product no longer exists carries product_id NULL. It skips
    -- the inventory write -- there is no balance to adjust -- but still
    -- records the movement, which is the audit trail that matters.
    IF v_location IS NOT NULL AND item.pid IS NOT NULL THEN
      UPDATE public.inventory_balances SET quantity = quantity + item.qty, updated_at = NOW()
       WHERE location_id = v_location AND product_id = item.pid AND tenant_id = v_sale.tenant_id;
    END IF;
    INSERT INTO public.movement_log (id, date, product_id, product_name, type, quantity, reason, user_id, tenant_id)
    VALUES (gen_random_uuid()::text, to_char(NOW(), 'YYYY-MM-DD'), item.pid, item.name, 'IN', item.qty,
            'Void sale: ' || p_id || COALESCE(' (' || p_reason || ')', ''),
            COALESCE(p_user_id::text, v_sale."bookedBy"), v_sale.tenant_id);
  END LOOP;

  IF UPPER(COALESCE(v_sale."paymentMethod",'')) = 'CREDIT' AND v_sale."shopId" IS NOT NULL THEN
    UPDATE public.clients
       SET outstanding_balance = GREATEST(0, COALESCE(outstanding_balance,0) - COALESCE(v_sale."totalAmount",0))
     WHERE id = v_sale."shopId" AND tenant_id = v_sale.tenant_id;
  END IF;

  UPDATE public.appointments
     SET sale_id = NULL, status = 'BOOKED'
   WHERE sale_id = p_id AND tenant_id = v_sale.tenant_id;

  UPDATE public.sales
     SET voided_at = NOW(),
         void_reason = p_reason,
         "paymentStatus" = 'VOIDED',
         status = 'VOIDED'
   WHERE id = p_id;
END;
$function$;

CREATE OR REPLACE FUNCTION public.unvoid_sale(p_id text, p_paid_amount numeric DEFAULT NULL::numeric, p_user_id uuid DEFAULT NULL::uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
-- void_unvoid_own_location_and_shop (20270113)
DECLARE
  v_sale     RECORD;
  item       RECORD;
  v_location UUID;
BEGIN
  SELECT * INTO v_sale FROM public.sales WHERE id = p_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Sale % not found', p_id; END IF;
  -- A signed-in or anonymous caller may unvoid only a bill of their own shop
  -- (platform admins excepted); anyone with the app's public key could call
  -- this before (20270113). auth.role() is NULL for the owner and for calls
  -- with no request (jobs, the SQL editor), which are unaffected. Same guard
  -- as PR 258's void_sale, so the two agree whichever lands first.
  IF COALESCE(auth.role(), '') IN ('anon', 'authenticated')
     AND v_sale.tenant_id IS DISTINCT FROM public.current_tenant_id()
     AND NOT COALESCE(public.is_global_admin(), false) THEN
    RAISE EXCEPTION 'Access denied';
  END IF;
  IF v_sale.voided_at IS NULL THEN
    UPDATE public.sales
       SET "paymentStatus" = 'PAID',
           "paidAmount"    = COALESCE(p_paid_amount, v_sale."totalAmount")
     WHERE id = p_id;
    RETURN;
  END IF;

  -- The location the sale took its stock from, so it is taken from there again (process_sale stores it); the
  -- oldest warehouse only for a sale saved without one, as before (20270113).
  v_location := v_sale.location_id;
  IF v_location IS NULL THEN
    SELECT id INTO v_location FROM public.inventory_locations
     WHERE tenant_id = v_sale.tenant_id AND type = 'WAREHOUSE'
     ORDER BY created_at ASC NULLS LAST LIMIT 1;
  END IF;

  FOR item IN
    SELECT si.product_id AS pid, COALESCE(si.quantity, 0) AS qty, si.product_name AS name
      FROM public.sale_items si
     WHERE si.sale_id = p_id AND si.deleted_at IS NULL
     ORDER BY si.line_no
  LOOP
    IF v_location IS NOT NULL AND item.pid IS NOT NULL THEN
      INSERT INTO public.inventory_balances (location_id, product_id, quantity, tenant_id)
      VALUES (v_location, item.pid, 0, v_sale.tenant_id)
      ON CONFLICT (location_id, product_id, tenant_id) DO NOTHING;

      UPDATE public.inventory_balances
         SET quantity   = GREATEST(0, quantity - item.qty),
             updated_at = NOW()
       WHERE location_id = v_location
         AND product_id  = item.pid
         AND tenant_id   = v_sale.tenant_id;
    END IF;

    -- products.stock is derived from inventory_balances by trg_sync_product_stock; a second writer here double-counted the movement.

    INSERT INTO public.movement_log (
      id, date, product_id, product_name, type, quantity, reason, user_id, tenant_id
    ) VALUES (
      gen_random_uuid()::text,
      to_char(NOW(), 'YYYY-MM-DD'),
      item.pid, item.name, 'OUT', item.qty,
      'Unvoid sale: ' || p_id,
      COALESCE(p_user_id::text, v_sale."bookedBy"),
      v_sale.tenant_id
    );
  END LOOP;

  UPDATE public.sales
     SET voided_at      = NULL,
         void_reason    = NULL,
         -- status is cleared too. void_sale sets status = 'VOIDED' and this
         -- did not undo it, so an un-voided sale had its stock and its payment
         -- restored while the general ledger went on excluding it -- every
         -- ledger reader tests status. The sale came back to life everywhere
         -- except the books. Latent, not active: no production sale is
         -- currently in that state.
         status         = NULL,
         "paymentStatus" = 'PAID',
         "paidAmount"    = COALESCE(p_paid_amount, "totalAmount")
   WHERE id = p_id;
END;
$function$;

REVOKE EXECUTE ON FUNCTION public.void_sale(text,text,uuid) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION public.unvoid_sale(text,numeric,uuid) FROM PUBLIC;
DO $g$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'anon') THEN
    REVOKE EXECUTE ON FUNCTION public.void_sale(text,text,uuid) FROM anon;
    REVOKE EXECUTE ON FUNCTION public.unvoid_sale(text,numeric,uuid) FROM anon;
  END IF;
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'authenticated') THEN
    GRANT EXECUTE ON FUNCTION public.void_sale(text,text,uuid) TO authenticated;
    GRANT EXECUTE ON FUNCTION public.unvoid_sale(text,numeric,uuid) TO authenticated;
  END IF;
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'service_role') THEN
    GRANT EXECUTE ON FUNCTION public.void_sale(text,text,uuid) TO service_role;
    GRANT EXECUTE ON FUNCTION public.unvoid_sale(text,numeric,uuid) TO service_role;
  END IF;
END
$g$;
