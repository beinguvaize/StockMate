-- unvoid_sale takes the batches again
-- ============================================================================
--
-- Fault 10 (fixture void-03-RECORDED). void_sale puts a sale's consumed
-- units back on their batches and deletes its sale_batch_consumption rows.
-- unvoid_sale takes the stock out again but never takes the batches, so the
-- batches keep units that are gone and the sale has no consumption rows.
--
-- The change: for a fulfilled sale, unvoid_sale takes batches for each line
-- exactly as process_sale does for a new bill (expiry first, then received
-- date, created_at; units no batch covers costed at products."costPrice"),
-- writes the consumption rows, and stores the sum as "totalCogs". This is
-- the frozen profit rule applied when the sale comes back, the same parity
-- as edit_sale (20270107): void_sale's restored batches are normally the
-- earliest in that order, so an unvoid right after a void takes the same
-- batches and the same cost. If other sales took those batches in between,
-- the unvoided sale is costed from what is on the shelf now, as a new bill
-- would be. The consumption the void deleted cannot be read back (it is
-- gone), which is why the rule is "as a new bill", not "the same rows".
--
-- Not changed: process_sale, void_sale's batch restore, the stock location
-- (20270113), the payment fields, attributes. Apply AFTER 20270113 (guarded
-- on the body it produces locally).

DO $chk$
BEGIN
  IF md5(pg_get_functiondef('public.unvoid_sale(text,numeric,uuid)'::regprocedure)) IS DISTINCT FROM '24292d5b1ab4cdc52d6f408c2b3c6a35' THEN
    RAISE EXCEPTION 'unvoid_sale is not the 20270113 definition: apply 20270113 first, or re-derive';
  END IF;
END
$chk$;

CREATE OR REPLACE FUNCTION public.unvoid_sale(p_id text, p_paid_amount numeric DEFAULT NULL::numeric, p_user_id uuid DEFAULT NULL::uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
-- void_unvoid_own_location_and_shop (20270113)
-- unvoid_takes_batches_again (20270115)
DECLARE
  v_sale     RECORD;
  item       RECORD;
  v_location UUID;
  v_fulfilled  boolean;
  v_remaining  numeric;
  v_batch      record;
  v_take       numeric;
  v_total_cogs numeric := 0;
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

  v_fulfilled := COALESCE(v_sale.fulfillment_status, 'FULFILLED') = 'FULFILLED';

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

    -- Take the batches again, exactly as process_sale does for a new bill
    -- (same order, same costPrice fallback for units no batch covers):
    -- void_sale put this sale's consumed units back on their batches and
    -- deleted its consumption rows, so without this the stock left again
    -- while the batches kept it (20270115).
    IF v_fulfilled AND item.pid IS NOT NULL THEN
      v_remaining := item.qty;
      FOR v_batch IN SELECT id, qty_remaining, unit_cost FROM public.product_batches
        WHERE tenant_id = v_sale.tenant_id AND product_id = item.pid
          AND deleted_at IS NULL AND qty_remaining > 0
        ORDER BY expiry_date ASC NULLS LAST, received_date ASC NULLS LAST, created_at ASC
      LOOP
        EXIT WHEN v_remaining <= 0;
        v_take := LEAST(v_batch.qty_remaining, v_remaining);
        v_total_cogs := v_total_cogs + v_take * COALESCE(v_batch.unit_cost, 0);
        INSERT INTO public.sale_batch_consumption (id, tenant_id, sale_id, product_id, batch_id, qty_taken, unit_cost)
        VALUES (gen_random_uuid(), v_sale.tenant_id, p_id, item.pid, v_batch.id, v_take, v_batch.unit_cost);
        UPDATE public.product_batches SET qty_remaining = qty_remaining - v_take, updated_at = NOW()
          WHERE id = v_batch.id;
        v_remaining := v_remaining - v_take;
      END LOOP;
      IF v_remaining > 0 THEN
        v_total_cogs := v_total_cogs + v_remaining *
          COALESCE((SELECT "costPrice" FROM public.products
                    WHERE id = item.pid AND tenant_id = v_sale.tenant_id), 0);
      END IF;
    END IF;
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
         "paidAmount"    = COALESCE(p_paid_amount, "totalAmount"),
         -- The cost of the batches just taken, as process_sale stores it.
         "totalCogs"     = CASE WHEN v_fulfilled THEN v_total_cogs ELSE "totalCogs" END
   WHERE id = p_id;
END;
$function$;
