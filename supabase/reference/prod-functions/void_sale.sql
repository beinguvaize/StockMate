CREATE OR REPLACE FUNCTION public.void_sale(p_id text, p_reason text DEFAULT NULL::text, p_user_id uuid DEFAULT NULL::uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- void_unvoid_own_location_and_shop (20270113)
-- sale_lines_never_silently_missing (20270116)
-- void_restores_only_unreturned (20270161)
DECLARE v_sale RECORD; v_consumption RECORD; item RECORD; v_location UUID;
  v_returned JSONB; v_ret_here NUMERIC; v_back NUMERIC;
BEGIN
  SELECT * INTO v_sale FROM public.sales WHERE id = p_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Sale % not found', p_id; END IF;
  -- A signed-in or anonymous caller may void only a bill of their own shop
  -- (platform admins excepted); anyone with the app's public key could call
  -- this before (20270113). auth.role() is NULL for the owner and for calls
  -- with no request (jobs, the SQL editor), which are unaffected. Same guard
  -- as PR 258's void_sale, so the two agree whichever lands first.
  IF COALESCE(auth.role(), '') IN ('anon', 'authenticated')
     AND NOT COALESCE(v_sale.tenant_id = public.current_tenant_id(), false)
     AND NOT COALESCE(public.is_global_admin(), false) THEN
    RAISE EXCEPTION 'Access denied';
  END IF;
  IF v_sale.voided_at IS NOT NULL THEN RETURN; END IF;

  -- return_with_refund (20270189): money was handed back on a return of
  -- this bill. Voiding would drop the return from the books while the
  -- cash book still says the money went out.
  IF EXISTS (SELECT 1 FROM public.client_refunds f
              JOIN public.sales_returns r ON r.id = f.return_id AND r.tenant_id = f.tenant_id
             WHERE r.sale_id = p_id AND r.tenant_id = v_sale.tenant_id
               AND r.deleted_at IS NULL AND f.deleted_at IS NULL) THEN
    RAISE EXCEPTION USING
      MESSAGE = 'Money was paid back on a return of this bill. Delete that refund first, then void the bill.',
      HINT    = 'RETURN_HAS_REFUND';
  END IF;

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
  -- The consumption rows hold only what is still out: process_sales_return
  -- already took the returned units off them, so the batches net exactly.
  DELETE FROM public.sale_batch_consumption WHERE sale_id = p_id;

  -- What this bill's live returns already put back on the shelf, per product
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

  -- Phase 5a: lines from sale_items, not the blob. product_name is the
  -- snapshot taken when the bill was issued, so the movement log records the
  -- name the customer saw even if the product has since been renamed.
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
    -- (lines of one product in line order); only the rest move (20270161).
    -- A line fully returned moves nothing and logs nothing.
    v_ret_here := GREATEST(0, LEAST(item.qty, COALESCE((v_returned->>item.pid)::numeric, 0)));
    IF v_ret_here > 0 THEN
      v_returned := jsonb_set(v_returned, ARRAY[item.pid], to_jsonb((v_returned->>item.pid)::numeric - v_ret_here));
    END IF;
    v_back := item.qty - v_ret_here;
    CONTINUE WHEN v_ret_here > 0 AND v_back <= 0;
    -- dispatch_costs_the_bill (20270192): a bill not dispatched yet never
    -- took its stock, so voiding it gives none back.
    CONTINUE WHEN v_sale.fulfillment_status = 'PENDING_DISPATCH';

    -- A line whose product no longer exists carries product_id NULL. It skips
    -- the inventory write -- there is no balance to adjust -- but still
    -- records the movement, which is the audit trail that matters.
    IF v_location IS NOT NULL AND item.pid IS NOT NULL THEN
      UPDATE public.inventory_balances SET quantity = quantity + v_back, updated_at = NOW()
       WHERE location_id = v_location AND product_id = item.pid AND tenant_id = v_sale.tenant_id;
    END IF;
    INSERT INTO public.movement_log (id, date, product_id, product_name, type, quantity, reason, user_id, tenant_id)
    VALUES (gen_random_uuid()::text, to_char(NOW(), 'YYYY-MM-DD'), item.pid, item.name, 'IN', v_back,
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
$function$
