CREATE OR REPLACE FUNCTION public.unvoid_sale(p_id text, p_paid_amount numeric DEFAULT NULL::numeric, p_user_id uuid DEFAULT NULL::uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- void_unvoid_own_location_and_shop (20270113)
-- unvoid_takes_batches_again (20270115)
-- sale_lines_never_silently_missing (20270116)
-- void_restores_only_unreturned (20270161)
DECLARE
  v_sale     RECORD;
  item       RECORD;
  v_location UUID;
  v_fulfilled  boolean;
  v_remaining  numeric;
  v_batch      record;
  v_take       numeric;
  v_total_cogs numeric := 0;
  v_returned   jsonb;
  v_ret_here   numeric;
  v_back       numeric;
BEGIN
  SELECT * INTO v_sale FROM public.sales WHERE id = p_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Sale % not found', p_id; END IF;
  -- A signed-in or anonymous caller may unvoid only a bill of their own shop
  -- (platform admins excepted); anyone with the app's public key could call
  -- this before (20270113). auth.role() is NULL for the owner and for calls
  -- with no request (jobs, the SQL editor), which are unaffected. Same guard
  -- as PR 258's void_sale, so the two agree whichever lands first.
  IF COALESCE(auth.role(), '') IN ('anon', 'authenticated')
     AND NOT COALESCE(v_sale.tenant_id = public.current_tenant_id(), false)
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

  -- dispatch_costs_the_bill (20270192): a dispatched bill is taken again
  -- with its batches and cost, like a fulfilled one.
  v_fulfilled := COALESCE(v_sale.fulfillment_status, 'FULFILLED') IN ('FULFILLED', 'DISPATCHED');

  -- What this bill's live returns already put back on the shelf, per product,
  -- which void_sale therefore did not bring back and this does not take again
  -- (20270161): their line rows, or the items list of a return whose line
  -- rows were never written (process_sales_return moves stock by that list).
  -- An undone return is deleted by reverse_sales_return, so it is not here.
  SELECT COALESCE(jsonb_object_agg(u.pid, u.qty), '{}'::jsonb) INTO v_returned
    FROM (SELECT l.pid, SUM(l.qty) AS qty
            FROM public.sales_returns r
            CROSS JOIN LATERAL (
              SELECT ri.product_id AS pid, COALESCE(ri.quantity, 0) AS qty
                FROM public.sales_return_items ri
               WHERE ri.return_id = r.id AND ri.tenant_id = r.tenant_id AND ri.deleted_at IS NULL
              UNION ALL
              SELECT x.id, COALESCE(x.quantity, 0)
                FROM jsonb_to_recordset(CASE WHEN jsonb_typeof(r.items) = 'array' THEN r.items ELSE '[]'::jsonb END)
                       AS x(id TEXT, quantity NUMERIC)
               WHERE NOT EXISTS (SELECT 1 FROM public.sales_return_items r2
                                  WHERE r2.return_id = r.id AND r2.tenant_id = r.tenant_id AND r2.deleted_at IS NULL)
            ) l
           WHERE r.sale_id = p_id AND r.tenant_id = v_sale.tenant_id AND r.deleted_at IS NULL
             AND l.pid IS NOT NULL AND l.qty > 0
           GROUP BY l.pid) u;

  FOR item IN
    SELECT si.product_id AS pid, COALESCE(si.quantity, 0) AS qty, si.product_name AS name, si.line_no::bigint AS ord
      FROM public.sale_items si
     WHERE si.sale_id = p_id AND si.deleted_at IS NULL
    UNION ALL
    -- A sale whose line rows were never written (write_sale_lines failed and
    -- logged it): its items JSON, which process_sale moved the stock by.
    SELECT x.id, COALESCE(x.quantity, 0), x.name, x.ord
      FROM ROWS FROM (jsonb_to_recordset(CASE WHEN jsonb_typeof(v_sale.items) = 'array' THEN v_sale.items ELSE '[]'::jsonb END)
                        AS (id TEXT, quantity NUMERIC, name TEXT))
           WITH ORDINALITY AS x(id, quantity, name, ord)
     WHERE COALESCE(x.quantity, 0) > 0
       AND NOT EXISTS (SELECT 1 FROM public.sale_items s2 WHERE s2.sale_id = p_id AND s2.deleted_at IS NULL)
     ORDER BY ord
  LOOP
    -- The units of this line a return already put back are set against it
    -- (lines of one product in line order); only the rest is taken again (20270161).
    -- A line fully returned moves nothing and logs nothing.
    v_ret_here := GREATEST(0, LEAST(item.qty, COALESCE((v_returned->>item.pid)::numeric, 0)));
    IF v_ret_here > 0 THEN
      v_returned := jsonb_set(v_returned, ARRAY[item.pid], to_jsonb((v_returned->>item.pid)::numeric - v_ret_here));
    END IF;
    v_back := item.qty - v_ret_here;
    CONTINUE WHEN v_ret_here > 0 AND v_back <= 0;
    -- dispatch_costs_the_bill (20270192): a bill not dispatched yet takes
    -- no stock (void_sale gave none back).
    CONTINUE WHEN v_sale.fulfillment_status = 'PENDING_DISPATCH';

    IF v_location IS NOT NULL AND item.pid IS NOT NULL THEN
      INSERT INTO public.inventory_balances (location_id, product_id, quantity, tenant_id)
      VALUES (v_location, item.pid, 0, v_sale.tenant_id)
      ON CONFLICT (location_id, product_id, tenant_id) DO NOTHING;

      UPDATE public.inventory_balances
         SET quantity   = GREATEST(0, quantity - v_back),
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
      item.pid, item.name, 'OUT', v_back,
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
      v_remaining := v_back;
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

  -- The cost this bill's live returns carry on their lines (20270117: the
  -- bill keeps the cost it was sold at, the return line the cost restored),
  -- so the P&L and GL still take it off once: the bill nets to the cost of
  -- the units taken again above (20270161). 0 with no return.
  IF v_fulfilled THEN
    v_total_cogs := v_total_cogs + COALESCE((
      SELECT SUM(ri.quantity * COALESCE(ri.cost_price, 0))
        FROM public.sales_return_items ri
        JOIN public.sales_returns r ON r.id = ri.return_id AND r.tenant_id = ri.tenant_id
       WHERE r.sale_id = p_id AND r.tenant_id = v_sale.tenant_id
         AND r.deleted_at IS NULL AND ri.deleted_at IS NULL), 0);
  END IF;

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
         -- The cost of the batches just taken, as process_sale stores it,
         -- plus the cost its live returns carry (20270161).
         "totalCogs"     = CASE WHEN v_fulfilled THEN v_total_cogs ELSE "totalCogs" END
   WHERE id = p_id;
END;
$function$
