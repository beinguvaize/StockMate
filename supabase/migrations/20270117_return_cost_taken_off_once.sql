-- A sales return's cost is taken off the books once, at the cost restored
-- ============================================================================
--
-- Fault 5. Approved by the owner ("fix 5") for this proposal only; the profit
-- rule is otherwise frozen. Captured production text of process_sales_return,
-- md5 5e2cf756e80d27535ac2cb95dde442e3; fixtures return-05/06-RECORDED.
--
-- The fault: a return of goods sold on a bill records its cost in two places
-- and every reader takes off both.
--   * process_sales_return gives the units back to the batches the sale drew
--     from (newest first) and lowers sales."totalCogs" by that cost
--     (cost_reversed);
--   * write_sales_return_lines records the line's cost_price from the sale's
--     FIRST consumption row, a different figure;
--   * get_pl_ranged takes COGS as sum("totalCogs") - sum(quantity x
--     cost_price), and the GL posts the sale at the lowered "totalCogs" and
--     the return's Dr Inventory / Cr COGS at quantity x cost_price.
-- Returning 4 of 5 units (sold at 43: 2 @ 8 + 3 @ 9): 35 back to the
-- batches, "totalCogs" 43 -> 8, line 4 x 8 = 32, P&L and GL COGS 8 - 32 = -24.
-- The true cost of the one unit kept is 8.
--
-- The change, and only this, inside process_sales_return:
--   * after a line's units go back to their batches, the line's cost_price
--     becomes the cost actually restored, per unit: (cost given back to the
--     batches + units with no batch on record x products."costPrice") /
--     quantity. In the example 35 / 4 = 8.75, so the line's cost is 35.
--     Unrounded, so quantity x cost_price is the restored cost; both readers
--     round the sum to paise.
--   * sales."totalCogs" is no longer lowered for that line. The sale keeps
--     the cost it was sold at (43), the return carries the cost restored
--     (35), and the P&L and GL take the return's cost from the line only:
--     43 - 35 = 8.
--   * cost_reversed now records what the return took off sales."totalCogs",
--     which is 0 for every line written as above. batch_restores still lists
--     each batch, quantity and unit cost given back, so nothing is lost.
--     reverse_sales_return (the 20270114 body, guarded below) adds
--     cost_reversed back to "totalCogs", so reversing a new return adds 0 and
--     reversing an old one adds back what it took: symmetric either way, with
--     no change to the reversal. The reversal deletes the return and its
--     lines, so the line's cost leaves the P&L and GL with it.
--   * A line that put nothing back on a batch (no sale, or units the sale
--     costed by the costPrice fallback) is left exactly as
--     write_sales_return_lines wrote it, as before.
--   * If a line that did put units back cannot be found (its row was not
--     written: write_sales_return_lines skips an item without a name or with
--     an unreadable quantity, and turns an error into a WARNING), the old
--     path is kept for that line: "totalCogs" is lowered by its restored cost
--     and cost_reversed records it. That line's cost then reaches the P&L
--     and GL once, through the sale.
--
-- Not changed: how a sale is costed (process_sale, edit_sale, unvoid_sale
-- still write "totalCogs"); which batches come back and in what order; the
-- warehouse the stock returns to; the movement log; units with no batch on
-- record still go through adjust_inventory_atomic; the replay guard; the
-- tenant check; the client balance; write_sales_return_lines,
-- gl_post_sales_returns, get_pl_ranged, reverse_sales_return; the signature,
-- SECURITY DEFINER and the absent search_path setting. Same signature, so
-- CREATE OR REPLACE keeps the grants. No table, column or trigger is added.
-- Rows already written are not touched (no data repair).
--
-- Aborts unless process_sales_return is the captured definition and
-- reverse_sales_return is the 20270114 body.

DO $chk$
BEGIN
  IF md5(pg_get_functiondef('public.process_sales_return(text,uuid,text,text,text,text,jsonb,numeric,text,date)'::regprocedure)) IS DISTINCT FROM '5e2cf756e80d27535ac2cb95dde442e3' THEN
    RAISE EXCEPTION 'process_sales_return is not the captured definition: re-capture and re-test before applying';
  END IF;
  IF (SELECT count(*) FROM pg_proc
       WHERE proname = 'process_sales_return' AND pronamespace = 'public'::regnamespace) <> 1 THEN
    RAISE EXCEPTION 'process_sales_return has more than one signature: resolve that first';
  END IF;
  -- The reversal's symmetry rests on it adding back cost_reversed.
  IF md5(pg_get_functiondef('public.reverse_sales_return(text,uuid)'::regprocedure)) IS DISTINCT FROM '3ef757c27bc37627d10cbd1efaec249c' THEN
    RAISE EXCEPTION 'reverse_sales_return is not the 20270114 definition: apply 20270114 first, or re-derive';
  END IF;
END
$chk$;

CREATE OR REPLACE FUNCTION public.process_sales_return(p_id text, p_tenant_id uuid, p_sale_id text, p_invoice_id text, p_client_id text, p_client_name text, p_items jsonb, p_total_amount numeric, p_reason text, p_date date)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
-- return_cost_taken_off_once (20270117)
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
BEGIN
  IF p_tenant_id <> public.current_tenant_id() AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Access denied';
  END IF;

  -- replay guard: the outbox replays this op when the network returns.
  IF EXISTS (SELECT 1 FROM public.sales_returns
              WHERE id = p_id
                AND (p_tenant_id IS NULL OR tenant_id = p_tenant_id)) THEN
    RETURN;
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
    p_items, p_total_amount, p_reason, p_date
  );

  SELECT id INTO v_location FROM public.inventory_locations
   WHERE tenant_id = p_tenant_id AND type = 'WAREHOUSE'
   ORDER BY created_at ASC NULLS LAST LIMIT 1;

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
        INSERT INTO public.inventory_balances (location_id, product_id, quantity, tenant_id)
        VALUES (v_location, v_pid, v_restored, p_tenant_id)
        ON CONFLICT (product_id, location_id)
        DO UPDATE SET quantity = public.inventory_balances.quantity + EXCLUDED.quantity,
                      updated_at = NOW();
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
        v_pid, NULL, v_left,
        'Sales return: ' || COALESCE(p_sale_id, p_id) || ' (no original cost on record)',
        'system', p_tenant_id, NULL, p_id, 'SALES_RETURN', true, NULL);
    END IF;
  END LOOP;

  -- cost_reversed: what this return took off sales."totalCogs" (0 unless a
  -- line row was missing); reverse_sales_return adds exactly this back.
  UPDATE public.sales_returns
     SET batch_restores = v_restores, cost_reversed = v_total_back
   WHERE id = p_id AND tenant_id = p_tenant_id;

  IF p_sale_id IS NOT NULL AND v_total_back > 0 THEN
    UPDATE public.sales
       SET "totalCogs" = GREATEST(0, COALESCE("totalCogs", 0) - v_total_back)
     WHERE id = p_sale_id AND tenant_id = p_tenant_id;
  END IF;

  -- return_credit_in_client_balance (20270102): the client's balance is
  -- re-summed from bills, payments and live return credit by the
  -- sales_returns trigger; it is no longer adjusted by hand here.
END;
$function$;

NOTIFY pgrst, 'reload schema';
