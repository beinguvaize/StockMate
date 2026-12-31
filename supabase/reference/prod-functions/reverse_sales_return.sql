CREATE OR REPLACE FUNCTION public.reverse_sales_return(p_return_id text, p_tenant_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- reverse_return_takes_from_where_it_put (20270114)
-- void_restores_only_unreturned (20270161)
DECLARE
  v_ret     RECORD;
  v_line    RECORD;
  v_r       JSONB;
  v_qty     NUMERIC;
  v_batch   UUID;
  v_pid     TEXT;
  v_cost    NUMERIC;
  v_location UUID;
  v_pids     TEXT[] := ARRAY[]::text[];
BEGIN
  IF NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Access denied';
  END IF;

  SELECT * INTO v_ret FROM public.sales_returns
    WHERE id = p_return_id AND tenant_id = p_tenant_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Return % not found', p_return_id; END IF;
  -- client_lock_order (20270237): the bill's client before the bill row, the
  -- order edit_sale and the replay use (no lock inversion).
  IF NOT public._lock_sale_client(v_ret.sale_id, p_tenant_id) THEN NULL; END IF;

  -- same_document_waits (20270274): the bill, then the return, are held from here and the return is
  -- read again: undone by another call in the meantime, it is not there to undo a second time.
  -- The bill's customer before the bill, as in void_sale.
  PERFORM pg_advisory_xact_lock(hashtextextended('client:' || s.tenant_id || ':' || s."shopId", 0))
     FROM public.sales s WHERE s.id = v_ret.sale_id AND s.tenant_id = p_tenant_id;
  PERFORM 1 FROM public.sales WHERE id = v_ret.sale_id AND tenant_id = p_tenant_id FOR NO KEY UPDATE;
  SELECT * INTO v_ret FROM public.sales_returns WHERE id = p_return_id AND tenant_id = p_tenant_id FOR UPDATE;
  IF v_ret.id IS NULL THEN RAISE EXCEPTION 'Return % not found', p_return_id; END IF;

  -- A voided bill did not bring back the units this return put back
  -- (20270161), so taking them out again would leave them gone.
  IF v_ret.sale_id IS NOT NULL AND EXISTS (
       SELECT 1 FROM public.sales
        WHERE id = v_ret.sale_id AND tenant_id = p_tenant_id AND voided_at IS NOT NULL) THEN
    RAISE EXCEPTION USING
      MESSAGE = 'This bill is voided. Unvoid it first, then record or undo its return.',
      HINT    = 'BILL_IS_VOIDED';
  END IF;

  -- return_with_refund (20270189): money was handed back on this return.
  -- Undoing it would leave the cash book saying it went out for nothing.
  IF EXISTS (SELECT 1 FROM public.client_refunds f
              WHERE f.tenant_id = p_tenant_id AND f.return_id = p_return_id
                AND f.deleted_at IS NULL) THEN
    RAISE EXCEPTION USING
      MESSAGE = 'Money was paid back on this return. Delete that refund first, then undo the return.',
      HINT    = 'RETURN_HAS_REFUND';
  END IF;

  -- The location the return put the goods back into. From 20270194 the
  -- return records it (restock_location_id: the bill's warehouse, or the
  -- oldest). A return recorded before that has none: it restored to the
  -- tenant's oldest warehouse, so they leave from there, as before.
  v_location := v_ret.restock_location_id;
  IF v_location IS NULL THEN
    SELECT id INTO v_location FROM public.inventory_locations
     WHERE tenant_id = p_tenant_id AND type = 'WAREHOUSE'
     ORDER BY created_at ASC NULLS LAST LIMIT 1;
  END IF;

  -- stock_rows_in_one_order (20270272): the stock row of every item the return touched, then the
  -- item, in the sale's order (20270262) and before their batches. Nothing is counted, no row made.
  DECLARE v_lock text;
  BEGIN
    FOR v_lock IN
      SELECT z.id FROM (
        SELECT si.product_id AS id FROM public.sales_return_items si WHERE si.return_id = p_return_id
        UNION ALL
        SELECT e.it->>'product_id' FROM jsonb_array_elements(COALESCE(v_ret.batch_restores, '[]'::jsonb)) AS e(it)
        UNION ALL
        SELECT b.product_id FROM jsonb_array_elements(COALESCE(v_ret.added_batches, '[]'::jsonb)) AS e(it)
          JOIN public.product_batches b ON b.id = (e.it->>'batch_id')::uuid
      ) z WHERE z.id IS NOT NULL GROUP BY z.id ORDER BY z.id COLLATE "C" LOOP
      PERFORM 1 FROM public.inventory_balances WHERE location_id = v_location AND product_id = v_lock FOR UPDATE;
      PERFORM 1 FROM public.products WHERE id = v_lock FOR NO KEY UPDATE;
    END LOOP;
  END;

  -- Stock leaves again.
  --
  -- Phase 5a: the lines come from sales_return_items, not the items blob.
  -- product_name is the snapshot taken when the return was recorded, so the
  -- movement log keeps the name the goods came back under. A line whose
  -- product has since been deleted carries product_id NULL: it skips the
  -- balance update -- there is no balance to adjust -- and still records the
  -- movement, which is the audit trail that matters.
  FOR v_line IN
    SELECT si.product_id AS pid,
           COALESCE(si.quantity, 0) AS qty,
           COALESCE(si.product_name, si.product_id) AS name
      FROM public.sales_return_items si
     WHERE si.return_id = p_return_id AND si.deleted_at IS NULL
     ORDER BY si.line_no
  LOOP
    IF v_line.pid IS NOT NULL AND v_location IS NOT NULL THEN
      UPDATE public.inventory_balances
        SET quantity = GREATEST(0, COALESCE(quantity,0) - v_line.qty),
            updated_at = NOW()
        WHERE product_id = v_line.pid AND tenant_id = p_tenant_id
          AND location_id = v_location;
    END IF;

    INSERT INTO public.movement_log
      (id, date, product_id, product_name, type, quantity, reason, tenant_id)
    VALUES (gen_random_uuid()::text, CURRENT_DATE, v_line.pid,
            v_line.name, 'OUT', v_line.qty,
            'Reversed sales return: ' || p_return_id, p_tenant_id);
  END LOOP;

  -- Put the cost back exactly where the return took it from. Without this the
  -- batch kept stock that had been sold and the sale's COGS stayed understated.
  --
  -- batch_restores stays a blob deliberately: it records which BATCH each unit
  -- went back to, not what was on the bill, and has no table of its own. That
  -- is a separate normalisation, not this one.
  FOR v_r IN SELECT * FROM jsonb_array_elements(COALESCE(v_ret.batch_restores, '[]'::jsonb)) LOOP
    v_batch := (v_r->>'batch_id')::UUID;
    v_pid   := (v_r->>'product_id')::TEXT;
    v_qty   := COALESCE((v_r->>'qty')::NUMERIC, 0);
    v_cost  := COALESCE((v_r->>'unit_cost')::NUMERIC, 0);
    CONTINUE WHEN v_qty <= 0;

    UPDATE public.product_batches
       SET qty_remaining = GREATEST(0, qty_remaining - v_qty), updated_at = NOW()
     WHERE id = v_batch;

    INSERT INTO public.sale_batch_consumption
      (id, tenant_id, sale_id, product_id, batch_id, qty_taken, unit_cost)
    VALUES (gen_random_uuid(), p_tenant_id, v_ret.sale_id, v_pid, v_batch, v_qty, v_cost);
  END LOOP;

  -- return_undo_retires_batch (20270196): units the return could not put
  -- back on a batch went in through adjust_inventory_atomic, which minted
  -- an ADJUSTMENT batch for them. Take those units off that batch again
  -- (never below 0, like the restores above); a batch now empty that no
  -- sale ever drew from is retired. From 20270196 the return records the
  -- batch (added_batches). A return recorded before has none: only a batch
  -- proven to be its own is retired -- same shop, ADJUSTMENT, this return's
  -- reason text, created in the same transaction as the return (and no
  -- other return of the shop shares that time), never drawn from, no more
  -- than the return brought back. Anything else is left as it is.
  IF v_ret.added_batches IS NOT NULL THEN
    FOR v_r IN SELECT * FROM jsonb_array_elements(v_ret.added_batches) LOOP
      v_batch := (v_r->>'batch_id')::UUID;
      v_qty   := COALESCE((v_r->>'qty')::NUMERIC, 0);
      CONTINUE WHEN v_batch IS NULL OR v_qty <= 0;
      UPDATE public.product_batches b
         SET qty_remaining = GREATEST(0, b.qty_remaining - v_qty),
             deleted_at    = CASE WHEN b.qty_remaining - v_qty <= 0
                                   AND NOT EXISTS (SELECT 1 FROM public.sale_batch_consumption c
                                                    WHERE c.batch_id = b.id)
                                  THEN NOW() END,
             updated_at    = NOW()
       WHERE b.id = v_batch AND b.tenant_id = p_tenant_id AND b.deleted_at IS NULL
      RETURNING b.product_id INTO v_pid;
      IF FOUND THEN v_pids := v_pids || v_pid; END IF;
    END LOOP;
  ELSIF (SELECT count(*) FROM public.sales_returns r
          WHERE r.tenant_id = p_tenant_id AND r.created_at = v_ret.created_at) = 1 THEN
    FOR v_pid, v_batch IN
      SELECT b.product_id, b.id
        FROM public.product_batches b
       WHERE b.tenant_id = p_tenant_id AND b.origin = 'ADJUSTMENT'
         AND b.deleted_at IS NULL AND b.created_at = v_ret.created_at
         AND b.note = 'Sales return: ' || COALESCE(v_ret.sale_id, v_ret.id) || ' (no original cost on record)'
         AND b.qty_received > 0 AND b.qty_remaining = b.qty_received
         AND NOT EXISTS (SELECT 1 FROM public.sale_batch_consumption c WHERE c.batch_id = b.id)
         AND b.qty_received <= (SELECT COALESCE(sum(si.quantity), 0) FROM public.sales_return_items si
                                 WHERE si.return_id = v_ret.id AND si.tenant_id = p_tenant_id
                                   AND si.product_id = b.product_id AND si.deleted_at IS NULL)
       FOR UPDATE OF b
    LOOP
      UPDATE public.product_batches
         SET qty_remaining = 0, deleted_at = NOW(), updated_at = NOW()
       WHERE id = v_batch;
      v_pids := v_pids || v_pid;
    END LOOP;
  END IF;
  FOR v_pid IN SELECT DISTINCT x FROM unnest(v_pids) AS x LOOP
    PERFORM public.recompute_product_cost(p_tenant_id, v_pid);
  END LOOP;

  IF v_ret.sale_id IS NOT NULL AND COALESCE(v_ret.cost_reversed, 0) > 0 THEN
    UPDATE public.sales
       SET "totalCogs" = COALESCE("totalCogs", 0) + v_ret.cost_reversed
     WHERE id = v_ret.sale_id AND tenant_id = p_tenant_id;
  END IF;

  -- return_credit_in_client_balance (20270102): the client's balance is
  -- re-summed from bills, payments and live return credit by the
  -- sales_returns trigger; it is no longer adjusted by hand here.

  -- sales_return_items cascades on this delete, so the lines go with it.
  DELETE FROM public.sales_returns WHERE id = p_return_id AND tenant_id = p_tenant_id;
END;
$function$
