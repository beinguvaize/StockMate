CREATE OR REPLACE FUNCTION public.process_sales_return(p_id text, p_tenant_id uuid, p_sale_id text, p_invoice_id text, p_client_id text, p_client_name text, p_items jsonb, p_total_amount numeric, p_reason text, p_date date, p_refund_amount numeric DEFAULT NULL::numeric, p_refund_method text DEFAULT NULL::text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- return_cost_taken_off_once (20270117)
-- void_restores_only_unreturned (20270161)
DECLARE
  v_item        JSONB;
  v_ord         BIGINT;
  v_pid         TEXT;
  v_name        TEXT;
  v_qty         NUMERIC;
  v_left        NUMERIC;
  v_take        NUMERIC;
  v_cons        RECORD;
  v_restored    NUMERIC;
  v_cost_back   NUMERIC;
  v_fallback    NUMERIC;
  v_total_back  NUMERIC := 0;
  v_location    UUID;
  v_restores    JSONB := '[]'::jsonb;
  v_rf_client   TEXT := NULLIF(btrim(COALESCE(p_client_id, '')), '');
  v_rf_value    NUMERIC;
  v_ql_found    BOOLEAN;
  v_ql_bill     JSONB;
  v_ql          RECORD;
  v_added       JSONB := '[]'::jsonb;
  v_new_batch   UUID;
BEGIN
  IF NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Access denied';
  END IF;

  -- replay guard: the outbox replays this op when the network returns.
  IF EXISTS (SELECT 1 FROM public.sales_returns
              WHERE id = p_id
                AND (p_tenant_id IS NULL OR tenant_id = p_tenant_id)) THEN
    RETURN;
  END IF;

  -- no_money_on_dead_bills (20270240): nor on a deleted bill. After the
  -- replay guard, before the voided check (deleting a bill voids it too, and
  -- a deleted bill cannot be unvoided first).
  IF p_sale_id IS NOT NULL AND EXISTS (
       SELECT 1 FROM public.sales
        WHERE id = p_sale_id AND tenant_id = p_tenant_id AND deleted_at IS NOT NULL) THEN
    RAISE EXCEPTION USING
      MESSAGE = 'This bill was deleted, so a return cannot be recorded on it.',
      HINT    = 'BILL_DELETED';
  END IF;

  -- A voided bill already brought back every unit not returned before it
  -- was voided; a return now would bring them back a second time, and
  -- unvoid_sale could not tell what the void gave back (20270161).
  -- After the replay guard, so a resend of a return already recorded stays
  -- a quiet no-op.
  IF p_sale_id IS NOT NULL AND EXISTS (
       SELECT 1 FROM public.sales
        WHERE id = p_sale_id AND tenant_id = p_tenant_id AND voided_at IS NOT NULL) THEN
    RAISE EXCEPTION USING
      MESSAGE = 'This bill is voided. Unvoid it first, then record or undo its return.',
      HINT    = 'BILL_IS_VOIDED';
  END IF;

  -- return_before_dispatch (20270193): a delivery bill not dispatched yet
  -- has taken no stock and no batch, so there is nothing to bring back:
  -- the return would add units that never left and take off cost never
  -- booked. Dispatch it first, or edit the bill. After the replay guard,
  -- so a resend of a recorded return stays a quiet no-op.
  IF p_sale_id IS NOT NULL AND EXISTS (
       SELECT 1 FROM public.sales
        WHERE id = p_sale_id AND tenant_id = p_tenant_id
          AND fulfillment_status = 'PENDING_DISPATCH') THEN
    RAISE EXCEPTION USING
      MESSAGE = 'This bill has not been dispatched yet. Dispatch it or edit the bill instead.',
      HINT    = 'RETURN_BEFORE_DISPATCH', ERRCODE = '23514';
  END IF;

  -- return_with_refund (20270189): "Pay back now" to a named customer
  -- needs the right to pay money back and a method. Checked before any
  -- stock moves; the amount itself is checked once the return is written.
  IF v_rf_client IS NOT NULL AND COALESCE(p_refund_amount, 0) <> 0 THEN
    IF NOT public.can_refund() THEN
      RAISE EXCEPTION USING
        MESSAGE = 'Only the owner, or a login allowed to edit Sales, can pay money back.',
        HINT    = 'REFUND_NOT_ALLOWED', ERRCODE = '42501';
    END IF;
    IF UPPER(btrim(COALESCE(p_refund_method, ''))) NOT IN ('CASH', 'UPI', 'BANK') THEN
      RAISE EXCEPTION USING
        MESSAGE = 'Choose how the money is paid back: Cash, UPI or Bank.',
        HINT    = 'REFUND_METHOD', ERRCODE = '22023';
    END IF;
  END IF;

  -- return_qty_limit (20270191): a bill line can be returned only as many
  -- times as it was sold. Per product: units returned by the bill's
  -- standing returns (an undone return is deleted and no longer counts)
  -- plus this return's units must not exceed the units the bill sold.
  -- After the replay guard, so a resend stays a quiet no-op. The bill row
  -- is locked first, so two returns at once take turns and the second
  -- counts the first. A return with no bill is not limited.
  -- client_lock_order (20270237): the bill's client first, then the bill row,
  -- the order edit_sale and the replay use (no lock inversion).
  IF NOT public._lock_sale_client(p_sale_id, p_tenant_id) THEN NULL; END IF;
  IF p_sale_id IS NOT NULL AND jsonb_typeof(p_items) = 'array' THEN
    SELECT CASE WHEN jsonb_typeof(s.items) = 'array' THEN s.items END
      INTO v_ql_bill
      FROM public.sales s
     WHERE s.id = p_sale_id AND s.tenant_id = p_tenant_id
     FOR UPDATE;
    v_ql_found := FOUND;
    -- 20270240: again with the bill row held. A void or delete that was
    -- running when the checks above read the bill has finished by now.
    IF EXISTS (SELECT 1 FROM public.sales
                WHERE id = p_sale_id AND tenant_id = p_tenant_id AND deleted_at IS NOT NULL) THEN
      RAISE EXCEPTION USING
        MESSAGE = 'This bill was deleted, so a return cannot be recorded on it.',
        HINT    = 'BILL_DELETED';
    ELSIF EXISTS (SELECT 1 FROM public.sales
                   WHERE id = p_sale_id AND tenant_id = p_tenant_id AND voided_at IS NOT NULL) THEN
      RAISE EXCEPTION USING
        MESSAGE = 'This bill is voided. Unvoid it first, then record or undo its return.',
        HINT    = 'BILL_IS_VOIDED';
    END IF;
    IF v_ql_found THEN
      -- same_document_waits (20270274): the two checks at the top once more, now that the bill is held.
      -- The same return sent twice at once is recorded once; a void that was running has finished.
      IF EXISTS (SELECT 1 FROM public.sales_returns WHERE id = p_id AND tenant_id = p_tenant_id) THEN
        RETURN;
      END IF;
      IF EXISTS (SELECT 1 FROM public.sales WHERE id = p_sale_id AND tenant_id = p_tenant_id AND voided_at IS NOT NULL) THEN
        RAISE EXCEPTION USING
          MESSAGE = 'This bill is voided. Unvoid it first, then record or undo its return.',
          HINT    = 'BILL_IS_VOIDED';
      END IF;
      SELECT a.pid, a.name, a.asked,
             COALESCE(sd.sold, 0) AS sold, COALESCE(bk.back, 0) AS back
        INTO v_ql
        FROM (SELECT e.it->>'id' AS pid,
                     (array_agg(e.it->>'name' ORDER BY e.ord))[1] AS name,
                     min(e.ord) AS first_ord,
                     sum((e.it->>'quantity')::numeric) AS asked
                FROM jsonb_array_elements(p_items) WITH ORDINALITY AS e(it, ord)
               WHERE NULLIF(btrim(e.it->>'id'), '') IS NOT NULL
                 AND COALESCE((e.it->>'quantity')::numeric, 0) > 0
               GROUP BY 1) a
        LEFT JOIN (
          SELECT x.it->>'id' AS pid, sum(x.q) AS sold FROM (
            SELECT b.it, CASE WHEN (b.it->>'quantity') ~ '^[0-9]+(\.[0-9]+)?$'
                              THEN (b.it->>'quantity')::numeric ELSE 0 END AS q
              FROM jsonb_array_elements(COALESCE(v_ql_bill, '[]'::jsonb)) AS b(it)
            UNION ALL
            SELECT jsonb_build_object('id', si.product_id), COALESCE(si.quantity, 0)
              FROM public.sale_items si
             WHERE v_ql_bill IS NULL AND si.sale_id = p_sale_id
               AND si.tenant_id = p_tenant_id AND si.deleted_at IS NULL
          ) x GROUP BY 1
        ) sd ON sd.pid = a.pid
        LEFT JOIN (
          SELECT ri.it->>'id' AS pid,
                 sum(CASE WHEN (ri.it->>'quantity') ~ '^[0-9]+(\.[0-9]+)?$'
                          THEN (ri.it->>'quantity')::numeric ELSE 0 END) AS back
            FROM public.sales_returns r,
                 jsonb_array_elements(CASE WHEN jsonb_typeof(r.items) = 'array'
                                           THEN r.items ELSE '[]'::jsonb END) AS ri(it)
           WHERE r.sale_id = p_sale_id AND r.tenant_id = p_tenant_id
             AND r.deleted_at IS NULL AND r.id <> p_id
           GROUP BY 1
        ) bk ON bk.pid = a.pid
       WHERE COALESCE(bk.back, 0) + a.asked > COALESCE(sd.sold, 0) + 0.0005
       ORDER BY a.first_ord
       LIMIT 1;
      IF FOUND THEN
        RAISE EXCEPTION USING
          MESSAGE = format('Only %s of %s left to return on this bill.',
                      trim_scale(GREATEST(v_ql.sold - v_ql.back, 0)),
                      COALESCE(NULLIF(btrim(v_ql.name), ''), v_ql.pid)),
          DETAIL  = format('Sold %s, already returned %s, this return asks for %s.',
                      trim_scale(v_ql.sold), trim_scale(v_ql.back), trim_scale(v_ql.asked)),
          HINT    = 'RETURN_QTY_EXCEEDS_SOLD', ERRCODE = '23514';
      END IF;
    END IF;
  END IF;

  -- Inserted first, and sales_returns.id is the primary key, so a duplicated
  -- offline replay aborts here before any stock moves. That guard is
  -- load-bearing — do not move this below the stock work.
  SET CONSTRAINTS public.sales_return_items_return_id_fkey DEFERRED;
  PERFORM public.write_sales_return_lines(p_id, p_tenant_id, p_sale_id, p_items);

  INSERT INTO public.sales_returns (
    id, tenant_id, sale_id, invoice_id, client_id, client_name,
    items, total_amount, reason, date
  ) VALUES (
    p_id, p_tenant_id, p_sale_id, p_invoice_id, p_client_id, p_client_name,
    -- gst_discount_followups (20270171): a flagged bill's refund is worked
    -- out from the lines just written; any other is the till's figure.
    p_items, public.sales_return_refund_total(p_id, p_tenant_id, p_sale_id, p_total_amount), p_reason, p_date
  );

  -- return_restocks_bill_location (20270194): the goods go back to the
  -- warehouse the bill was sold from (sales.location_id).
  -- return_goes_back_on_the_van (20270198): a van bill's goods go back
  -- on that van, the mirror of the van sale, while the van and its
  -- location are live and the bill's route (if any) is not closed.
  -- The oldest warehouse, as before, when there is no bill, the bill has
  -- no location, a deleted warehouse, or a van that is gone or whose
  -- route is closed. Recorded on the return (restock_location_id);
  -- reverse_sales_return takes it from there.
  SELECT l.id INTO v_location
    FROM public.sales s
    JOIN public.inventory_locations l
      ON l.id = s.location_id AND l.tenant_id = s.tenant_id
     AND l.type = 'WAREHOUSE' AND l.deleted_at IS NULL
   WHERE p_sale_id IS NOT NULL AND s.id = p_sale_id AND s.tenant_id = p_tenant_id;
  IF v_location IS NULL AND p_sale_id IS NOT NULL THEN
    SELECT l.id INTO v_location
      FROM public.sales s
      JOIN public.inventory_locations l
        ON l.id = s.location_id AND l.tenant_id = s.tenant_id
       AND l.type = 'VEHICLE' AND l.deleted_at IS NULL
     WHERE s.id = p_sale_id AND s.tenant_id = p_tenant_id
       AND NOT EXISTS (SELECT 1 FROM public.vehicles v
                        WHERE v.tenant_id = s.tenant_id AND v.id = l.reference_id
                          AND v.deleted_at IS NOT NULL)
       AND (NULLIF(btrim(COALESCE(s.route_id, '')), '') IS NULL
            OR EXISTS (SELECT 1 FROM public.routes r
                        WHERE r.id = s.route_id AND r.tenant_id = s.tenant_id
                          AND r.deleted_at IS NULL
                          AND UPPER(COALESCE(r.status, '')) NOT IN
                              ('RECONCILED', 'COMPLETED', 'CLOSED', 'CANCELLED')));
  END IF;
  IF v_location IS NULL THEN
    SELECT id INTO v_location FROM public.inventory_locations
     WHERE tenant_id = p_tenant_id AND type = 'WAREHOUSE'
     ORDER BY created_at ASC NULLS LAST LIMIT 1;
  END IF;

  -- stock_rows_in_one_order (20270265): the rows of every product that comes back, then the
  -- products, in process_sale's order (20270262) and before their batches. Nothing is counted here.
  IF v_location IS NOT NULL THEN
    DECLARE v_lock text;
    BEGIN
      FOR v_lock IN SELECT e.it->>'id' FROM jsonb_array_elements(p_items) AS e(it)
                     WHERE e.it->>'id' IS NOT NULL AND COALESCE((e.it->>'quantity')::NUMERIC, 0) > 0
                     GROUP BY 1 ORDER BY (e.it->>'id') COLLATE "C" LOOP
        INSERT INTO public.inventory_balances (location_id, product_id, quantity, tenant_id)
        VALUES (v_location, v_lock, 0, p_tenant_id) ON CONFLICT DO NOTHING;
        PERFORM 1 FROM public.inventory_balances WHERE location_id = v_location AND product_id = v_lock FOR UPDATE;
        PERFORM 1 FROM public.products WHERE id = v_lock FOR NO KEY UPDATE;
      END LOOP;
    END;
  END IF;

  -- WITH ORDINALITY: write_sales_return_lines numbers each item's line by
  -- its place in p_items, which is how the line is found again below.
  FOR v_item, v_ord IN SELECT e.it, e.ord FROM jsonb_array_elements(p_items) WITH ORDINALITY AS e(it, ord)
  LOOP
    v_pid  := (v_item->>'id')::TEXT;
    v_name := COALESCE(v_item->>'name', v_pid);
    v_qty  := COALESCE((v_item->>'quantity')::NUMERIC, 0);
    CONTINUE WHEN v_qty <= 0;

    v_left      := v_qty;
    v_restored  := 0;
    v_cost_back := 0;
    -- Read before this line's stock moves (adjust_inventory_atomic below
    -- re-averages it): the cost the sale gave units no batch covered.
    SELECT COALESCE("costPrice", 0) INTO v_fallback FROM public.products
     WHERE id = v_pid AND tenant_id = p_tenant_id;
    v_fallback := COALESCE(v_fallback, 0);

    IF p_sale_id IS NOT NULL THEN
      -- Reverse of the FIFO draw: the sale took the oldest batch first, so the
      -- newest one it reached is the first to go back. Ordered by the batch's
      -- own dates because every consumption row for a sale shares one
      -- transaction timestamp and cannot be ordered by created_at.
      FOR v_cons IN
        SELECT c.*
          FROM public.sale_batch_consumption c
          JOIN public.product_batches b ON b.id = c.batch_id
         WHERE c.sale_id = p_sale_id AND c.product_id = v_pid
           AND c.tenant_id = p_tenant_id AND c.qty_taken > 0
         ORDER BY b.received_date DESC NULLS FIRST, b.created_at DESC
         FOR UPDATE OF c
      LOOP
        EXIT WHEN v_left <= 0;
        v_take := LEAST(v_cons.qty_taken, v_left);

        UPDATE public.product_batches
           SET qty_remaining = qty_remaining + v_take, updated_at = NOW()
         WHERE id = v_cons.batch_id;

        IF v_cons.qty_taken - v_take <= 0 THEN
          DELETE FROM public.sale_batch_consumption WHERE id = v_cons.id;
        ELSE
          UPDATE public.sale_batch_consumption
             SET qty_taken = qty_taken - v_take, updated_at = NOW()
           WHERE id = v_cons.id;
        END IF;

        v_restores := v_restores || jsonb_build_object(
          'batch_id', v_cons.batch_id, 'product_id', v_pid,
          'qty', v_take, 'unit_cost', v_cons.unit_cost);

        v_cost_back := v_cost_back + v_take * v_cons.unit_cost;
        v_restored  := v_restored + v_take;
        v_left      := v_left - v_take;
      END LOOP;
    END IF;

    IF v_restored > 0 THEN
      IF v_location IS NOT NULL THEN
        BEGIN
          INSERT INTO public.inventory_balances (location_id, product_id, quantity, tenant_id)
          VALUES (v_location, v_pid, v_restored, p_tenant_id)
          ON CONFLICT (product_id, location_id)
          DO UPDATE SET quantity = public.inventory_balances.quantity + EXCLUDED.quantity,
                        updated_at = NOW();
        EXCEPTION WHEN unique_violation THEN
          -- first_stock_at_once (20270262): another sale or move made this product's first row
          -- here in the same instant and met the table's other key. The row is there now.
          INSERT INTO public.inventory_balances (location_id, product_id, quantity, tenant_id)
          VALUES (v_location, v_pid, v_restored, p_tenant_id)
          ON CONFLICT (product_id, location_id)
          DO UPDATE SET quantity = public.inventory_balances.quantity + EXCLUDED.quantity,
                        updated_at = NOW();
        END;
      END IF;

      INSERT INTO public.movement_log
        (id, date, product_id, product_name, type, quantity, reason, tenant_id)
      VALUES (gen_random_uuid()::text, CURRENT_DATE, v_pid, v_name, 'IN', v_restored,
              'Sales return: ' || COALESCE(p_sale_id, p_id) || ' (original cost restored)',
              p_tenant_id);

      -- The line carries the cost restored, and the sale keeps the cost it
      -- was sold at, so every reader takes this cost off once (20270117).
      UPDATE public.sales_return_items
         SET cost_price = (v_cost_back + v_left * v_fallback) / v_qty,
             updated_at = NOW()
       WHERE return_id = p_id AND tenant_id = p_tenant_id
         AND line_no = v_ord AND quantity = v_qty AND deleted_at IS NULL;
      IF NOT FOUND THEN
        -- No line row to carry it: the old path, through the sale's cost.
        v_total_back := v_total_back + v_cost_back;
      END IF;
    END IF;

    IF v_left > 0 THEN
      PERFORM public.adjust_inventory_atomic(
        v_pid, v_location, v_left,
        'Sales return: ' || COALESCE(p_sale_id, p_id) || ' (no original cost on record)',
        'system', p_tenant_id, 'RETURN', p_id, 'SALES_RETURN', true, NULL);
      -- return_undo_retires_batch (20270196): when it can price the units,
      -- adjust_inventory_atomic mints an ADJUSTMENT batch for them, in this
      -- transaction, with this reason. Record which one, so an undo of this
      -- return retires exactly that batch.
      SELECT b.id INTO v_new_batch
        FROM public.product_batches b
       WHERE b.tenant_id = p_tenant_id AND b.product_id = v_pid
         AND b.origin = 'ADJUSTMENT' AND b.created_at = now()
         AND b.qty_received = v_left AND b.deleted_at IS NULL
         AND b.note = 'Sales return: ' || COALESCE(p_sale_id, p_id) || ' (no original cost on record)'
         AND NOT v_added @> jsonb_build_array(jsonb_build_object('batch_id', b.id))
         AND NOT EXISTS (SELECT 1 FROM public.sales_returns r
                          WHERE r.tenant_id = p_tenant_id
                            AND r.added_batches @> jsonb_build_array(jsonb_build_object('batch_id', b.id)))
       ORDER BY b.id LIMIT 1;
      IF v_new_batch IS NOT NULL THEN
        v_added := v_added || jsonb_build_object('batch_id', v_new_batch, 'product_id', v_pid, 'qty', v_left);
      END IF;
    END IF;
  END LOOP;

  -- cost_reversed: what this return took off sales."totalCogs" (0 unless a
  -- line row was missing); reverse_sales_return adds exactly this back.
  UPDATE public.sales_returns
     SET batch_restores = v_restores, added_batches = v_added, cost_reversed = v_total_back,
         restock_location_id = v_location
   WHERE id = p_id AND tenant_id = p_tenant_id;

  IF p_sale_id IS NOT NULL AND v_total_back > 0 THEN
    UPDATE public.sales
       SET "totalCogs" = GREATEST(0, COALESCE("totalCogs", 0) - v_total_back)
     WHERE id = p_sale_id AND tenant_id = p_tenant_id;
  END IF;

  -- return_credit_in_client_balance (20270102): the client's balance is
  -- re-summed from bills, payments and live return credit by the
  -- sales_returns trigger; it is no longer adjusted by hand here.

  -- return_with_refund (20270189): money paid back with the return.
  -- Walk-in: the full value, at once (Cash unless told otherwise) -- the
  -- cash-book row a walk-in return never had; its journal already credits
  -- Cash, so the refund posts no GL line. Named customer: only when asked,
  -- within the credit they hold after this return (_client_refund_insert).
  SELECT total_amount INTO v_rf_value FROM public.sales_returns
   WHERE id = p_id AND tenant_id = p_tenant_id;
  IF v_rf_client IS NULL THEN
    IF COALESCE(v_rf_value, 0) > 0 THEN
      PERFORM public._client_refund_insert('RFD-' || p_id, p_tenant_id, NULL, p_id,
        COALESCE(NULLIF(p_refund_amount, 0), v_rf_value), COALESCE(NULLIF(btrim(p_refund_method), ''), 'CASH'),
        p_date, NULL, NULL, 'RETURN');
    END IF;
  ELSIF COALESCE(p_refund_amount, 0) <> 0 THEN
    PERFORM public._client_refund_insert('RFD-' || p_id, p_tenant_id, v_rf_client, p_id,
      p_refund_amount, p_refund_method, p_date, NULL, NULL, 'RETURN');
  END IF;
END;
$function$
