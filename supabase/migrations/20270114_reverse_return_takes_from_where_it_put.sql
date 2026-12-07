-- reverse_sales_return takes the goods from where the return put them
-- ============================================================================
--
-- Fault 9 (captured production text, md5 2cb4f121...; fixture
-- return-03-RECORDED). Reversing a return lowers the product's balance at
-- EVERY location (the UPDATE has no location filter), so a shop with a van
-- or a second store loses the returned quantity once per location.
--
-- process_sales_return puts returned goods into the tenant's oldest
-- warehouse (its own lookup, ordered by created_at; units with no
-- consumption on record go through adjust_inventory_atomic with no location,
-- which also lands in a warehouse). The reversal now takes them from that
-- same warehouse only. A shop with no warehouse had nothing restored to a
-- balance by the return, and now has nothing taken by the reversal.
--
-- Not changed: batches, totalCogs, the movement log, the hard delete of the
-- return, the tenant check, attributes (no search_path setting, as on
-- production). Aborts unless the live body is the captured one.

DO $chk$
BEGIN
  IF md5(pg_get_functiondef('public.reverse_sales_return(text,uuid)'::regprocedure)) IS DISTINCT FROM '2cb4f12100381699dbc1cb7cd32140ab' THEN
    RAISE EXCEPTION 'reverse_sales_return is not the captured definition: re-capture and re-test before applying';
  END IF;
END
$chk$;

CREATE OR REPLACE FUNCTION public.reverse_sales_return(p_return_id text, p_tenant_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
-- reverse_return_takes_from_where_it_put (20270114)
DECLARE
  v_ret     RECORD;
  v_line    RECORD;
  v_r       JSONB;
  v_qty     NUMERIC;
  v_batch   UUID;
  v_pid     TEXT;
  v_cost    NUMERIC;
  v_location UUID;
BEGIN
  IF p_tenant_id <> public.current_tenant_id() AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Access denied';
  END IF;

  SELECT * INTO v_ret FROM public.sales_returns
    WHERE id = p_return_id AND tenant_id = p_tenant_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Return % not found', p_return_id; END IF;

  -- The location the return put the goods back into: process_sales_return
  -- restores to the tenant's oldest warehouse, so they leave from there.
  SELECT id INTO v_location FROM public.inventory_locations
   WHERE tenant_id = p_tenant_id AND type = 'WAREHOUSE'
   ORDER BY created_at ASC NULLS LAST LIMIT 1;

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
$function$;
