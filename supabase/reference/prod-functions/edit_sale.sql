CREATE OR REPLACE FUNCTION public.edit_sale(p_id text, p_items jsonb, p_total_amount numeric, p_payment_method text DEFAULT 'CASH'::text, p_payment_status text DEFAULT 'PAID'::text, p_paid_amount numeric DEFAULT NULL::numeric, p_date text DEFAULT NULL::text, p_shop_id text DEFAULT NULL::text, p_user_id uuid DEFAULT NULL::uuid, p_tenant_id uuid DEFAULT NULL::uuid, p_gst_after_discount boolean DEFAULT false, p_discount numeric DEFAULT NULL::numeric)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- edit_sale_costs_like_process_sale (20270107)
DECLARE
  v_tenant_id UUID; v_user_tenant UUID; v_is_admin BOOLEAN;
  v_sale RECORD; v_loc UUID; v_old RECORD; v_con RECORD; item RECORD;
  v_remaining NUMERIC; v_batch RECORD; v_take NUMERIC;
  v_paid NUMERIC; v_status TEXT; v_outstanding NUMERIC; v_total_rounded NUMERIC;
  v_client_name TEXT; v_eff_date TEXT; v_total_cogs NUMERIC := 0;
BEGIN
  -- caller check (20270209): the login named in p_user_id must be a login of the caller's own shop
  IF p_user_id IS NOT NULL AND NOT public.is_global_admin()
     AND NOT EXISTS (SELECT 1 FROM public.users cc_u
                      WHERE cc_u.id = p_user_id::text AND cc_u.tenant_id = public.current_tenant_id()) THEN
    RAISE EXCEPTION 'Access denied';
  END IF;
  IF NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin() THEN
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

  -- dispatch_costs_the_bill (20270192): a dispatched bill has its batches and cost too.
  IF COALESCE(v_sale.fulfillment_status, 'FULFILLED') IN ('FULFILLED', 'DISPATCHED') THEN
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

  -- credit_bill_paid_is_replay_owned (20270236): a client's CREDIT bill holds
  -- only what the client's payments give it, and the replay
  -- (_fifo_replay_client_payments) decides that: counter payments
  -- ('CP-' || bill) and older receipts spread over credit bills by age, new
  -- receipts on the bills they name or by age. The paid typed on the edit
  -- was written as is, and the sales trigger does not re-spread a credit bill
  -- for a paid change: typed 300 on a bill whose counter money sits on an
  -- older bill counted the 300 twice; typed 0 dropped money the bill held.
  -- Now, against the bill's stored paid (capped at the new total; a bill
  -- made credit by this edit: its client receipt money):
  --   typed above  -> refused, nothing saved: money for a credit bill is a
  --                   payment (Collect payment on the client's page);
  --   typed below  -> the stored paid stays, the rest of the edit saves, and
  --                   app.edit_sale_paid_kept says so (edit_sale's answer
  --                   carries it as paid_kept where it returns one);
  --   equal / none -> the stored paid stays.
  -- A cash (UPI, card) bill made credit while it holds money of its own is
  -- refused after write_sale_lines below, with its own sentence: that money
  -- was taken already, so "take it on the client's page" would book it twice.
  -- The replay sets the paid when the total, date, method or client changes.
  -- A credit bill of no client is unchanged.
  PERFORM set_config('app.edit_sale_paid_kept', '', true);
  IF UPPER(COALESCE(p_payment_method, 'CASH')) = 'CREDIT' AND p_shop_id IS NOT NULL
     AND EXISTS (SELECT 1 FROM public.clients WHERE id = p_shop_id AND tenant_id = v_tenant_id) THEN
    DECLARE
      v_cb_base NUMERIC; v_cb_typed NUMERIC; v_cb_who TEXT;
    BEGIN
      v_cb_base := LEAST(v_total_rounded, GREATEST(0, ROUND((CASE
                     WHEN UPPER(COALESCE(v_sale."paymentMethod", 'CASH')) = 'CREDIT' THEN COALESCE(v_sale."paidAmount", 0)
                     ELSE COALESCE(v_sale.receipt_paid, 0) END)::numeric, 2)));
      IF p_paid_amount IS NOT NULL THEN
        v_cb_typed := LEAST(v_total_rounded, GREATEST(0, ROUND(p_paid_amount, 2)));
        IF v_cb_typed > v_cb_base
           AND (UPPER(COALESCE(v_sale."paymentMethod", 'CASH')) = 'CREDIT'
                OR ROUND((COALESCE(v_sale."paidAmount", 0) - COALESCE(v_sale.receipt_paid, 0))::numeric, 2) <= 0) THEN
          SELECT COALESCE(NULLIF(TRIM(name), ''), 'the client') INTO v_cb_who
            FROM public.clients WHERE id = p_shop_id AND tenant_id = v_tenant_id;
          RAISE EXCEPTION USING
            MESSAGE = 'Money for a credit bill is recorded as a payment. Take the ' || chr(8377)
                      || to_char(v_cb_typed - v_cb_base, 'FM999999999990.00') || ' on '
                      || v_cb_who || '''s page (Collect payment), then edit the bill.',
            HINT = 'CREDIT_PAID_IS_PAYMENTS';
        ELSIF v_cb_typed < v_cb_base THEN
          PERFORM set_config('app.edit_sale_paid_kept', v_cb_base::text, true);
        END IF;
      END IF;
    END;
    v_paid := CASE WHEN UPPER(COALESCE(v_sale."paymentMethod", 'CASH')) = 'CREDIT'
                   THEN LEAST(v_total_rounded, GREATEST(0, ROUND(COALESCE(v_sale."paidAmount", 0)::numeric, 2)))
                   ELSE 0 END;
    v_status := CASE WHEN v_paid >= v_total_rounded AND v_total_rounded > 0 THEN 'PAID'
                     WHEN v_paid > 0 THEN 'PARTIAL' ELSE 'UNPAID' END;
    v_outstanding := GREATEST(0, v_total_rounded - v_paid);
  END IF;

  PERFORM public.write_sale_lines(p_id, v_tenant_id, p_items);
  -- credit_bill_paid_is_replay_owned (20270236): a bill holding money of its
  -- own (till money, later collections: paid less client receipts) is not made
  -- credit: a credit bill holds only the client's payments, so that money left
  -- the cash book, whatever was typed. One case stays allowed: a bill paid in
  -- full at the till, sent with paid 0. That is what the web sends when a
  -- credit sale was rung up as cash and only the method is corrected.
  -- Here, after sale_edit_keeps_collections' check (later collections: its
  -- sentence wins when it is applied); a refusal rolls the whole edit back.
  IF UPPER(COALESCE(p_payment_method, 'CASH')) = 'CREDIT'
     AND UPPER(COALESCE(v_sale."paymentMethod", 'CASH')) <> 'CREDIT' AND p_shop_id IS NOT NULL
     AND EXISTS (SELECT 1 FROM public.clients WHERE id = p_shop_id AND tenant_id = v_tenant_id) THEN
    DECLARE
      v_cb_own NUMERIC := ROUND((COALESCE(v_sale."paidAmount", 0) - COALESCE(v_sale.receipt_paid, 0))::numeric, 2);
      v_cb_coll NUMERIC;
    BEGIN
      SELECT COALESCE(SUM(CASE WHEN note = 'Collection reversed' THEN -amount ELSE amount END), 0) INTO v_cb_coll
        FROM public.account_transactions
       WHERE ref_type = 'SALE' AND ref_id = p_id AND tenant_id = v_tenant_id
         AND note IN ('Collection on sale', 'Collection reversed');
      IF v_cb_own > 0
         AND NOT (COALESCE(p_paid_amount, -1) = 0 AND v_cb_coll = 0 AND COALESCE(v_sale.receipt_paid, 0) = 0
                  AND v_cb_own >= ROUND(COALESCE(v_sale."totalAmount", 0)::numeric, 2)) THEN
        RAISE EXCEPTION USING
          MESSAGE = chr(8377) || to_char(v_cb_own, 'FM999999999990.00')
                    || CASE WHEN v_cb_coll > 0 THEN ' was already collected on this bill.'
                            ELSE ' was already taken at the counter on this bill.' END
                    || ' A credit bill cannot hold counter money: keep the payment method as it is (the rest stays owed).'
                    || CASE WHEN v_cb_coll > 0 THEN ''
                            ELSE ' Only if the money was given back: save the bill with Received 0 first, then make it credit.' END,
          HINT = 'TILL_MONEY_ON_BILL';
      END IF;
    END;
  END IF;

  UPDATE public.sales SET items = p_items, "totalAmount" = v_total_rounded,
    "paymentMethod" = p_payment_method, "paymentStatus" = v_status, "paidAmount" = v_paid,
    "shopId" = p_shop_id, date = v_eff_date,
    gst_after_discount = COALESCE(p_gst_after_discount, false),
    -- 20270179: the discount is saved in this call. NULL (older callers)
    -- keeps the stored one. Stored as sent; no figure is worked from it.
    discount = COALESCE(p_discount, discount)
  WHERE id = p_id AND tenant_id = v_tenant_id;

  -- dispatch_costs_the_bill (20270192): a dispatched bill has its batches and cost too.
  IF COALESCE(v_sale.fulfillment_status, 'FULFILLED') IN ('FULFILLED', 'DISPATCHED') THEN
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

  -- invoice_for_paid_named_bills (20270176): every bill of a named client
  -- keeps its invoice, paid or not. The soft DELETE above left the old row
  -- in place; bring it back with the edited figures (its number and
  -- delivery fields stay).
  IF p_shop_id IS NOT NULL
     AND (v_outstanding > 0
          OR EXISTS (SELECT 1 FROM public.clients
                      WHERE id = p_shop_id AND tenant_id = v_tenant_id)) THEN
    SELECT name INTO v_client_name FROM public.clients WHERE id = p_shop_id AND tenant_id = v_tenant_id;
    INSERT INTO public.invoices (id, tenant_id, invoice_number, client_id, client_name, sale_id,
      invoice_date, grand_total, paid_amount, payment_status, items, created_at, delivery_status)
    VALUES ('INV-' || p_id, v_tenant_id,
      'INV-' || lpad((COALESCE((SELECT count(*)+1 FROM public.invoices WHERE tenant_id=v_tenant_id),1))::text, 4, '0'),
      p_shop_id, COALESCE(v_client_name, 'Walk-in'), p_id, v_eff_date, v_total_rounded, v_paid, v_status, p_items, NOW(),
      CASE WHEN v_outstanding > 0 THEN 'PENDING' END)
    ON CONFLICT (id) DO UPDATE
      SET deleted_at     = NULL,
          client_id      = EXCLUDED.client_id,
          client_name    = EXCLUDED.client_name,
          invoice_date   = EXCLUDED.invoice_date,
          grand_total    = EXCLUDED.grand_total,
          paid_amount    = EXCLUDED.paid_amount,
          payment_status = EXCLUDED.payment_status,
          items          = EXCLUDED.items
      WHERE public.invoices.tenant_id = v_tenant_id;
  END IF;
END;
$function$
