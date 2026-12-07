-- edit_sale costs an edited bill by the same rule as a new bill
-- ============================================================================
--
-- Approved by the owner ("fix 4"). Captured production text, md5
-- 0a6e24fb2135e69282fb5d0ba2d778a5; fixtures edit-01/02-RECORDED.
--
-- The fault: after an edit, edit_sale re-consumes batches ordered by
-- received_date, created_at (no expiry) and costs units no batch covers at
-- ZERO. process_sale orders by expiry_date, received_date, created_at and
-- costs uncovered units at products."costPrice". So editing a bill changes
-- its profit even when nothing about the goods changed, and an edit beyond
-- the batches shows those units as pure profit.
--
-- The change, and only this: the re-consumption loop gets process_sale's
-- ORDER BY and process_sale's costPrice fallback, copied from the captured
-- process_sale text (lines 172 and 188-192). totalCogs stays unrounded, as
-- in process_sale. No id tie-break is added (process_sale has none).
-- process_sale, the reversal, stock, payments, invoices, the signature,
-- SECURITY DEFINER and the absent search_path setting are all unchanged.
-- Same signature, so CREATE OR REPLACE keeps the grants.
--
-- Not changed (stated so it is not mistaken for part of this fix): the edit
-- re-costs the lines as a fresh sale would AT THE TIME OF THE EDIT. The
-- reversal puts this bill's consumed units back on their batches, so a bill
-- edited after a batch that sorts earlier has arrived (or after costPrice
-- moved) gets a different cost even with the same quantities. That is
-- process_sale's rule applied at edit time (fixture edit-07).
--
-- Aborts unless the live definition is the captured one.

DO $chk$
DECLARE
  v_md5 text;
BEGIN
  SELECT md5(pg_get_functiondef(p.oid)) INTO v_md5
    FROM pg_proc p
   WHERE p.oid = 'public.edit_sale(text,jsonb,numeric,text,text,numeric,text,text,uuid,uuid)'::regprocedure;
  IF v_md5 IS DISTINCT FROM '0a6e24fb2135e69282fb5d0ba2d778a5' THEN
    RAISE EXCEPTION 'edit_sale is not the captured definition (md5 %): re-capture and re-test before applying', v_md5;
  END IF;
  IF (SELECT count(*) FROM pg_proc
       WHERE proname = 'edit_sale' AND pronamespace = 'public'::regnamespace) <> 1 THEN
    RAISE EXCEPTION 'edit_sale has more than one signature: resolve that first';
  END IF;
END
$chk$;

CREATE OR REPLACE FUNCTION public.edit_sale(p_id text, p_items jsonb, p_total_amount numeric, p_payment_method text DEFAULT 'CASH'::text, p_payment_status text DEFAULT 'PAID'::text, p_paid_amount numeric DEFAULT NULL::numeric, p_date text DEFAULT NULL::text, p_shop_id text DEFAULT NULL::text, p_user_id uuid DEFAULT NULL::uuid, p_tenant_id uuid DEFAULT NULL::uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
-- edit_sale_costs_like_process_sale (20270107)
DECLARE
  v_tenant_id UUID; v_user_tenant UUID; v_is_admin BOOLEAN;
  v_sale RECORD; v_loc UUID; v_old RECORD; v_con RECORD; item RECORD;
  v_remaining NUMERIC; v_batch RECORD; v_take NUMERIC;
  v_paid NUMERIC; v_status TEXT; v_outstanding NUMERIC; v_total_rounded NUMERIC;
  v_client_name TEXT; v_eff_date TEXT; v_total_cogs NUMERIC := 0;
BEGIN
  IF p_tenant_id <> public.current_tenant_id() AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Access denied';
  END IF;

  SELECT tenant_id, (roles @> ARRAY['GLOBAL_ADMIN']::text[]) INTO v_user_tenant, v_is_admin
  FROM public.users WHERE id = p_user_id::text LIMIT 1;
  IF v_user_tenant IS NULL THEN RAISE EXCEPTION 'User not found or has no tenant assignment'; END IF;
  IF p_tenant_id IS NOT NULL AND COALESCE(v_is_admin, FALSE) THEN v_tenant_id := p_tenant_id;
  ELSE v_tenant_id := v_user_tenant; END IF;

  SELECT * INTO v_sale FROM public.sales WHERE id = p_id AND tenant_id = v_tenant_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Sale % not found', p_id; END IF;

  IF EXISTS (SELECT 1 FROM public.sales_returns WHERE sale_id = p_id AND tenant_id = v_tenant_id) THEN
    RAISE EXCEPTION 'Cannot edit a sale that has returns. Reverse the return first.';
  END IF;
  IF EXISTS (SELECT 1 FROM public.invoices WHERE sale_id = p_id AND tenant_id = v_tenant_id AND id <> 'INV-' || p_id) THEN
    RAISE EXCEPTION 'Sale already converted to a GST invoice. Edit the invoice instead.';
  END IF;

  v_loc := v_sale.location_id;
  v_eff_date := COALESCE(p_date, v_sale.date);

  -- Resolve default warehouse if the original sale had no location.
  -- Must happen BEFORE the reversal loop so inventory_balances is correctly
  -- credited back (the new-items block also resolves this way — both blocks
  -- now use the same location, preventing double-deduction).
  IF v_loc IS NULL THEN
    SELECT id INTO v_loc FROM public.inventory_locations
      WHERE tenant_id = v_tenant_id AND type = 'WAREHOUSE'
      ORDER BY created_at ASC NULLS LAST LIMIT 1;
  END IF;

  IF COALESCE(v_sale.fulfillment_status, 'FULFILLED') = 'FULFILLED' THEN
    FOR v_old IN SELECT * FROM jsonb_to_recordset(COALESCE(v_sale.items, '[]'::jsonb))
                              AS x(id TEXT, quantity NUMERIC, name TEXT) LOOP
      IF v_loc IS NOT NULL THEN
        UPDATE public.inventory_balances
          SET quantity = COALESCE(quantity,0) + v_old.quantity, updated_at = NOW()
          WHERE location_id = v_loc AND product_id = v_old.id AND tenant_id = v_tenant_id;
      END IF;
      -- products.stock is derived from inventory_balances by trg_sync_product_stock; writing it here deducted the same units a second time.
      INSERT INTO public.movement_log (id, date, product_id, product_name, type, quantity, reason, user_id, tenant_id)
      VALUES (gen_random_uuid()::text, v_eff_date, v_old.id, v_old.name, 'IN', v_old.quantity,
              'Sale edit reversal: ' || p_id, p_user_id::text, v_tenant_id);
    END LOOP;
    FOR v_con IN SELECT * FROM public.sale_batch_consumption WHERE sale_id = p_id AND tenant_id = v_tenant_id LOOP
      UPDATE public.product_batches SET qty_remaining = qty_remaining + v_con.qty_taken, updated_at = NOW()
        WHERE id = v_con.batch_id;
    END LOOP;
    DELETE FROM public.sale_batch_consumption WHERE sale_id = p_id AND tenant_id = v_tenant_id;
  END IF;

  DELETE FROM public.invoices WHERE id = 'INV-' || p_id AND tenant_id = v_tenant_id;

  v_total_rounded := ROUND(COALESCE(p_total_amount, 0), 2);
  IF p_paid_amount IS NOT NULL THEN
    v_paid := GREATEST(0, ROUND(p_paid_amount, 2));
    IF v_paid >= v_total_rounded THEN v_status := 'PAID'; v_paid := v_total_rounded;
    ELSIF v_paid > 0 THEN v_status := 'PARTIAL'; ELSE v_status := 'UNPAID'; END IF;
  ELSE
    v_status := UPPER(COALESCE(p_payment_status, 'PAID'));
    IF v_status = 'PAID' THEN
      v_paid := v_total_rounded;
    ELSE
      -- Caller said nothing about the payment: keep what was already
      -- collected, capped at the new total in case the sale shrank.
      v_paid := LEAST(GREATEST(0, COALESCE(v_sale."paidAmount", 0)), v_total_rounded);
      -- Keep the status honest about the amount we just preserved.
      IF v_paid >= v_total_rounded AND v_total_rounded > 0 THEN v_status := 'PAID';
      ELSIF v_paid > 0 THEN v_status := 'PARTIAL';
      END IF;
    END IF;
  END IF;
  v_outstanding := GREATEST(0, v_total_rounded - v_paid);

  PERFORM public.write_sale_lines(p_id, v_tenant_id, p_items);

  UPDATE public.sales SET items = p_items, "totalAmount" = v_total_rounded,
    "paymentMethod" = p_payment_method, "paymentStatus" = v_status, "paidAmount" = v_paid,
    "shopId" = p_shop_id, date = v_eff_date
  WHERE id = p_id AND tenant_id = v_tenant_id;

  IF COALESCE(v_sale.fulfillment_status, 'FULFILLED') = 'FULFILLED' THEN
    FOR item IN SELECT * FROM jsonb_to_recordset(p_items)
                             AS x(id TEXT, quantity NUMERIC, name TEXT) LOOP
      IF v_loc IS NOT NULL THEN
        INSERT INTO public.inventory_balances (location_id, product_id, quantity, tenant_id)
        VALUES (v_loc, item.id, 0, v_tenant_id)
        ON CONFLICT (location_id, product_id, tenant_id) DO NOTHING;
        UPDATE public.inventory_balances
          SET quantity = GREATEST(0, quantity - item.quantity), updated_at = NOW()
          WHERE location_id = v_loc AND product_id = item.id AND tenant_id = v_tenant_id;
      END IF;
      -- products.stock is derived from inventory_balances by trg_sync_product_stock; writing it here deducted the same units a second time.
      INSERT INTO public.movement_log (id, date, product_id, product_name, type, quantity, reason, user_id, tenant_id)
      VALUES (gen_random_uuid()::text, v_eff_date, item.id, item.name, 'OUT', item.quantity,
              'Sale edit: ' || p_id, p_user_id::text, v_tenant_id);
      v_remaining := item.quantity;
      FOR v_batch IN SELECT id, qty_remaining, unit_cost FROM public.product_batches
        WHERE tenant_id = v_tenant_id AND product_id = item.id AND deleted_at IS NULL AND qty_remaining > 0
        -- Same order as process_sale: earliest expiry first.
        ORDER BY expiry_date ASC NULLS LAST, received_date ASC NULLS LAST, created_at ASC LOOP
        EXIT WHEN v_remaining <= 0;
        v_take := LEAST(v_batch.qty_remaining, v_remaining);
        v_total_cogs := v_total_cogs + v_take * COALESCE(v_batch.unit_cost, 0);
        INSERT INTO public.sale_batch_consumption (id, tenant_id, sale_id, product_id, batch_id, qty_taken, unit_cost)
        VALUES (gen_random_uuid(), v_tenant_id, p_id, item.id, v_batch.id, v_take, v_batch.unit_cost);
        UPDATE public.product_batches SET qty_remaining = qty_remaining - v_take, updated_at = NOW()
          WHERE id = v_batch.id;
        v_remaining := v_remaining - v_take;
      END LOOP;

      -- Same fallback as process_sale: units no batch covers are costed at
      -- the product's current cost price, not at zero.
      IF v_remaining > 0 THEN
        v_total_cogs := v_total_cogs + v_remaining *
          COALESCE((SELECT "costPrice" FROM public.products
                    WHERE id = item.id AND tenant_id = v_tenant_id), 0);
      END IF;
    END LOOP;
    UPDATE public.sales SET "totalCogs" = v_total_cogs WHERE id = p_id AND tenant_id = v_tenant_id;
  END IF;

  IF p_shop_id IS NOT NULL AND v_outstanding > 0 THEN
    SELECT name INTO v_client_name FROM public.clients WHERE id = p_shop_id AND tenant_id = v_tenant_id;
    INSERT INTO public.invoices (id, tenant_id, invoice_number, client_id, client_name, sale_id,
      invoice_date, grand_total, paid_amount, payment_status, items, created_at)
    VALUES ('INV-' || p_id, v_tenant_id,
      'INV-' || lpad((COALESCE((SELECT count(*)+1 FROM public.invoices WHERE tenant_id=v_tenant_id),1))::text, 4, '0'),
      p_shop_id, COALESCE(v_client_name, 'Walk-in'), p_id, v_eff_date, v_total_rounded, v_paid, v_status, p_items, NOW())
    ON CONFLICT (id) DO NOTHING;
  END IF;
END;
$function$;
