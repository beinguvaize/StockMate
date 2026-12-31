CREATE OR REPLACE FUNCTION public.process_sale(p_id text, p_shop_id text DEFAULT NULL::text, p_items jsonb DEFAULT '[]'::jsonb, p_total_amount numeric DEFAULT 0, p_payment_method text DEFAULT 'cash'::text, p_payment_status text DEFAULT 'PAID'::text, p_date text DEFAULT NULL::text, p_user_id uuid DEFAULT NULL::uuid, p_location_id uuid DEFAULT NULL::uuid, p_route_id text DEFAULT NULL::text, p_tenant_id uuid DEFAULT NULL::uuid, p_delivery_method text DEFAULT 'PICKUP'::text, p_source_app text DEFAULT 'WEB'::text, p_paid_amount numeric DEFAULT NULL::numeric, p_discount numeric DEFAULT 0, p_sold_at timestamp with time zone DEFAULT NULL::timestamp with time zone, p_bill_no text DEFAULT NULL::text, p_bill_series text DEFAULT NULL::text, p_gst_after_discount boolean DEFAULT false)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  item             RECORD;
  v_tenant_id      UUID;
  v_user_tenant    UUID;
  v_is_admin       BOOLEAN;
  v_source_location UUID;
  v_location_type  TEXT;
  v_sale_type      TEXT;
  v_fulfillment_status TEXT;
  v_remaining      NUMERIC;
  v_batch          RECORD;
  v_take           NUMERIC;
  v_paid           NUMERIC;
  v_status         TEXT;
  v_outstanding    NUMERIC;
  v_total_rounded  NUMERIC;
  v_client_name    TEXT;
  v_total_cogs     NUMERIC := 0;
  v_credit_limit   NUMERIC;
  v_client_owes    NUMERIC;
  v_bill_no        TEXT;
  v_bill_date      DATE;
  v_bill_fy        TEXT;
  v_bill_m         TEXT[];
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

  -- replay guard: the outbox replays this op when the network returns.
  IF EXISTS (SELECT 1 FROM public.sales
              WHERE id = p_id
                AND (p_tenant_id IS NULL OR tenant_id = p_tenant_id)) THEN
    RETURN;
  END IF;


  SELECT tenant_id, (roles @> ARRAY['GLOBAL_ADMIN']::text[])
    INTO v_user_tenant, v_is_admin
  FROM public.users WHERE id = p_user_id::text LIMIT 1;
  IF v_user_tenant IS NULL THEN RAISE EXCEPTION 'User not found or has no tenant assignment'; END IF;

  IF p_tenant_id IS NOT NULL AND COALESCE(v_is_admin, FALSE) THEN
    v_tenant_id := p_tenant_id;
  ELSE
    v_tenant_id := v_user_tenant;
  END IF;

  IF EXISTS (SELECT 1 FROM public.sales WHERE id = p_id AND tenant_id = v_tenant_id) THEN RETURN; END IF;
  -- bill_date_check (20270223): a real date (no range: a wrong till clock must not strand a paid bill); NULL = today.
  PERFORM public._bill_date_checked(p_date, false);

  -- device_bill_series (20270120). After the replay guard, so a resend of a
  -- bill that is already saved is a no-op whatever number it carries.
  -- p_bill_no: a number a registered device gave the bill offline,
  -- <prefix>/<yy-yy>/<n>; checked and stored, never changed. p_bill_series
  -- 'W': the server gives the next number of the shop's shared web series in
  -- this transaction, so a bill that fails takes no number (gapless). Both
  -- NULL (every build before this one): no bill number, as before.
  IF p_bill_no IS NOT NULL AND p_bill_series IS NOT NULL THEN
    RAISE EXCEPTION 'BILL_NO_INVALID: send a bill number or a series, not both'
      USING ERRCODE = 'invalid_parameter_value';
  END IF;
  IF p_bill_no IS NOT NULL OR p_bill_series IS NOT NULL THEN
    -- The financial year is the bill's own date as printed: p_date (the
    -- device numbers from it too), else sold_at when this function keeps it
    -- (the window below), else today in India.
    v_bill_date := COALESCE(
      CASE WHEN p_date ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}' THEN left(p_date, 10)::date END,
      CASE WHEN p_sold_at IS NOT NULL
            AND p_sold_at <= now() + interval '10 minutes'
            AND p_sold_at >= now() - interval '60 days'
           THEN (p_sold_at AT TIME ZONE 'Asia/Kolkata')::date END,
      (now() AT TIME ZONE 'Asia/Kolkata')::date);
    v_bill_fy := public.current_indian_fy(v_bill_date);   -- '2026-27'
    IF p_bill_series IS NOT NULL THEN
      IF p_bill_series <> 'W' THEN
        RAISE EXCEPTION 'BILL_SERIES_UNKNOWN: the server numbers only the shared web series W, not %', p_bill_series
          USING ERRCODE = 'invalid_parameter_value';
      END IF;
      v_bill_no := 'W/' || right(v_bill_fy, 5) || '/'
                   || public.next_invoice_number(v_tenant_id, 'BILL:W', v_bill_fy)::text;
    ELSE
      v_bill_m := regexp_match(p_bill_no, '^([A-Z][1-9][0-9]{0,2})/([0-9]{2}-[0-9]{2})/([1-9][0-9]*)$');
      IF v_bill_m IS NULL OR length(p_bill_no) > 16 THEN
        RAISE EXCEPTION 'BILL_NO_INVALID: % is not a bill number (<device>/<yy-yy>/<n>, at most 16 characters)', p_bill_no
          USING ERRCODE = 'invalid_parameter_value';
      END IF;
      IF NOT EXISTS (SELECT 1 FROM public._shop_devices
                      WHERE tenant_id = v_tenant_id AND prefix = v_bill_m[1]) THEN
        RAISE EXCEPTION 'BILL_NO_UNKNOWN_SERIES: no device of this shop numbers bills %', v_bill_m[1]
          USING ERRCODE = 'invalid_parameter_value';
      END IF;
      IF v_bill_m[2] <> right(v_bill_fy, 5) THEN
        RAISE EXCEPTION 'BILL_NO_WRONG_YEAR: bill % is dated % (financial year %)', p_bill_no, v_bill_date, right(v_bill_fy, 5)
          USING ERRCODE = 'invalid_parameter_value';
      END IF;
      IF EXISTS (SELECT 1 FROM public.sales WHERE tenant_id = v_tenant_id AND bill_no = p_bill_no) THEN
        RAISE EXCEPTION 'BILL_NO_TAKEN: bill number % is already on another bill of this shop', p_bill_no
          USING ERRCODE = 'unique_violation';
      END IF;
      v_bill_no := p_bill_no;
      -- The highest number seen per device series and year, so a device that
      -- lost its counter can ask for it (register_device).
      INSERT INTO public.invoice_counters (tenant_id, series, fy, last_number)
      VALUES (v_tenant_id, 'BILL:' || v_bill_m[1], v_bill_fy, v_bill_m[3]::bigint)
      ON CONFLICT (tenant_id, series, fy)
      DO UPDATE SET last_number = GREATEST(public.invoice_counters.last_number, EXCLUDED.last_number),
                    updated_at  = now();
    END IF;
  END IF;

  v_total_rounded := ROUND(COALESCE(p_total_amount, 0), 2);

  IF p_paid_amount IS NOT NULL THEN
    v_paid := GREATEST(0, ROUND(p_paid_amount, 2));
    IF v_paid >= v_total_rounded THEN
      v_status := 'PAID'; v_paid := v_total_rounded;
    ELSIF v_paid > 0 THEN
      v_status := 'PARTIAL';
    ELSE
      v_status := 'UNPAID';
    END IF;
  ELSE
    v_status := UPPER(COALESCE(p_payment_status, 'PAID'));
    v_paid   := CASE WHEN v_status = 'PAID' THEN v_total_rounded ELSE 0 END;
  END IF;
  v_outstanding := GREATEST(0, v_total_rounded - v_paid);

  -- Credit limit. Only a sale that actually adds to what a client owes
  -- can breach one, so a paid-in-full bill never consults it. 0 is NO
  -- LIMIT, matching both existing readers and the fact that every client
  -- in production is still on the default.
  IF p_shop_id IS NOT NULL AND v_outstanding > 0 THEN
    SELECT COALESCE(credit_limit, 0), COALESCE(outstanding_balance, 0), name
      INTO v_credit_limit, v_client_owes, v_client_name
    FROM public.clients
    WHERE id = p_shop_id AND tenant_id = v_tenant_id AND deleted_at IS NULL;

    IF COALESCE(v_credit_limit, 0) > 0
       AND COALESCE(v_client_owes, 0) + v_outstanding > v_credit_limit
       -- till_sales (20270184): an offline till bill is accepted and flagged
       -- by till_process_sale; only it sets this, for this sale id only.
       AND NOT COALESCE(NULLIF(current_setting('app.till_offline_accept', true), '') = p_id, false) THEN
      RAISE EXCEPTION 'CREDIT_LIMIT_EXCEEDED: % already owes %, and this bill adds % against an approved limit of %',
        COALESCE(v_client_name, p_shop_id), ROUND(COALESCE(v_client_owes,0),2), ROUND(v_outstanding,2), ROUND(v_credit_limit,2)
        USING ERRCODE = 'check_violation';
    END IF;
  END IF;

  IF p_location_id IS NOT NULL THEN
    v_source_location := p_location_id;
  ELSE
    SELECT id INTO v_source_location FROM public.inventory_locations
      WHERE tenant_id = v_tenant_id AND type = 'WAREHOUSE'
      ORDER BY created_at ASC NULLS LAST LIMIT 1;
    IF v_source_location IS NULL THEN
      INSERT INTO public.inventory_locations (id, tenant_id, name, type)
      VALUES (gen_random_uuid(), v_tenant_id, 'Main Warehouse', 'WAREHOUSE')
      RETURNING id INTO v_source_location;
    END IF;
  END IF;

  SELECT type INTO v_location_type FROM public.inventory_locations WHERE id = v_source_location;

  v_sale_type := CASE WHEN v_location_type = 'VEHICLE' THEN 'VAN_SALE' ELSE 'POS' END;
  v_fulfillment_status := CASE
    WHEN UPPER(COALESCE(p_delivery_method,'PICKUP')) = 'DELIVERY' THEN 'PENDING_DISPATCH'
    ELSE 'FULFILLED' END;

  -- Stop sale on negative stock, when the shop has asked for it.
  -- Services are exempt (nothing to go negative) and so is a delivery,
  -- which has not been fulfilled at the counter yet.
  IF v_fulfillment_status = 'FULFILLED'
     -- till_sales (20270184): see the credit limit above.
     AND NOT COALESCE(NULLIF(current_setting('app.till_offline_accept', true), '') = p_id, false)
     AND COALESCE((SELECT bp.block_negative_stock FROM public.business_profile bp
                    WHERE bp.tenant_id = v_tenant_id LIMIT 1), FALSE) THEN
    FOR item IN
      SELECT x.name AS nm, x.quantity AS want, COALESCE(b.quantity, 0) AS have
      FROM jsonb_to_recordset(p_items) AS x(id TEXT, quantity NUMERIC, name TEXT)
      JOIN public.products p ON p.id = x.id AND p.tenant_id = v_tenant_id
      LEFT JOIN public.inventory_balances b
        ON b.product_id = x.id AND b.tenant_id = v_tenant_id
       AND b.location_id = v_source_location
      WHERE COALESCE(p.product_type, 'GOODS') <> 'SERVICE'
        AND COALESCE(b.quantity, 0) < x.quantity
      ORDER BY x.name LIMIT 1
    LOOP
      RAISE EXCEPTION 'NEGATIVE_STOCK_BLOCKED: % has % in stock and this bill needs %',
        item.nm, ROUND(item.have::numeric, 2), ROUND(item.want::numeric, 2)
        USING ERRCODE = 'check_violation';
    END LOOP;
  END IF;

  SET CONSTRAINTS public.sale_items_sale_id_fkey DEFERRED;
  PERFORM public.write_sale_lines(p_id, v_tenant_id, p_items);

  INSERT INTO public.sales (
    id, "shopId", items, "totalAmount", "paymentMethod", "paymentStatus", "paidAmount",
    date, "bookedBy", tenant_id, "vehicleId", sale_type, route_id,
    delivery_method, fulfillment_status, source_app, location_id, discount, sold_at, bill_no, gst_after_discount
  ) VALUES (
    p_id, p_shop_id, p_items, v_total_rounded, p_payment_method, v_status, v_paid,
    p_date, p_user_id::text, v_tenant_id,
    (SELECT reference_id FROM public.inventory_locations WHERE id = v_source_location AND type = 'VEHICLE'),
    v_sale_type, p_route_id,
    UPPER(COALESCE(p_delivery_method,'PICKUP')),
    v_fulfillment_status,
    UPPER(COALESCE(p_source_app, 'WEB')),
    v_source_location, ROUND(COALESCE(p_discount, 0), 2),
    CASE WHEN p_sold_at IS NOT NULL
          AND p_sold_at <= now() + interval '10 minutes'
          AND p_sold_at >= now() - interval '60 days'
         THEN p_sold_at END,
    v_bill_no,
    -- gst_after_order_discount (20270170): which rule the total was worked out by.
    COALESCE(p_gst_after_discount, false)
  );

  IF v_fulfillment_status = 'FULFILLED' THEN
    -- stock_locks_in_order (20270262): take this bill's stock rows, then their products,
    -- in one order for every bill, so two bills with the same products in another order
    -- wait for each other instead of locking each other out. Nothing is counted here.
    DECLARE v_lock text;
    BEGIN
      FOR v_lock IN SELECT x.id FROM jsonb_to_recordset(p_items) AS x(id TEXT)
                     WHERE x.id IS NOT NULL GROUP BY x.id ORDER BY x.id COLLATE "C" LOOP
        INSERT INTO public.inventory_balances (location_id, product_id, quantity, tenant_id)
        VALUES (v_source_location, v_lock, 0, v_tenant_id) ON CONFLICT DO NOTHING;
        PERFORM 1 FROM public.inventory_balances WHERE location_id = v_source_location AND product_id = v_lock FOR UPDATE;
        PERFORM 1 FROM public.products WHERE id = v_lock FOR NO KEY UPDATE;
      END LOOP;
    END;
    FOR item IN SELECT * FROM jsonb_to_recordset(p_items) AS x(id TEXT, quantity NUMERIC, name TEXT) LOOP
      INSERT INTO public.inventory_balances (location_id, product_id, quantity, tenant_id)
      VALUES (v_source_location, item.id, 0, v_tenant_id)
      ON CONFLICT DO NOTHING;
      UPDATE public.inventory_balances
        SET quantity = GREATEST(0, quantity - item.quantity), updated_at = NOW()
        WHERE location_id = v_source_location AND product_id = item.id AND tenant_id = v_tenant_id;
      -- first_sales_at_once (20270261): no row of this shop was updated though the
      -- place has one for this product: refuse, never save a bill that takes no stock.
      IF NOT FOUND AND EXISTS (SELECT 1 FROM public.inventory_balances
           WHERE location_id = v_source_location AND product_id = item.id) THEN
        RAISE EXCEPTION 'The stock record of % at this place is filed under another shop, so the bill was not saved.', COALESCE(item.name, item.id)
          USING HINT = 'STOCK_ROW_OF_ANOTHER_SHOP';
      END IF;
      -- products.stock is derived from inventory_balances by trg_sync_product_stock; writing it here deducted the same units a second time.
      INSERT INTO public.movement_log (id, date, product_id, product_name, type, quantity, reason, user_id, tenant_id)
      VALUES (gen_random_uuid()::text, p_date, item.id, item.name, 'OUT', item.quantity,
        CASE WHEN v_sale_type = 'VAN_SALE'
             THEN 'Van Sale: ' || p_id || COALESCE(' (Route: ' || p_route_id || ')', '')
             ELSE 'Sale: ' || p_id END,
        p_user_id::text, v_tenant_id);
      v_remaining := item.quantity;
      FOR v_batch IN SELECT id, qty_remaining, unit_cost FROM public.product_batches
        WHERE tenant_id = v_tenant_id AND product_id = item.id
          AND deleted_at IS NULL AND qty_remaining > 0
        ORDER BY expiry_date ASC NULLS LAST, received_date ASC NULLS LAST, created_at ASC
      LOOP
        EXIT WHEN v_remaining <= 0;
        v_take := LEAST(v_batch.qty_remaining, v_remaining);
        v_total_cogs := v_total_cogs + v_take * COALESCE(v_batch.unit_cost, 0);
        INSERT INTO public.sale_batch_consumption (id, tenant_id, sale_id, product_id, batch_id, qty_taken, unit_cost)
        VALUES (gen_random_uuid(), v_tenant_id, p_id, item.id, v_batch.id, v_take, v_batch.unit_cost);
        UPDATE public.product_batches SET qty_remaining = qty_remaining - v_take, updated_at = NOW()
          WHERE id = v_batch.id;
        v_remaining := v_remaining - v_take;
      END LOOP;

      -- Unbatched remainder: stock added via manual adjustment has no batch,
      -- so the FIFO loop above finds nothing and the quantity used to be
      -- costed at ZERO — inflating profit to ~100% on those units. Fall back
      -- to the product's current cost price for whatever no batch covered.
      IF v_remaining > 0 THEN
        v_total_cogs := v_total_cogs + v_remaining *
          COALESCE((SELECT "costPrice" FROM public.products
                    WHERE id = item.id AND tenant_id = v_tenant_id), 0);
      END IF;
    END LOOP;

    UPDATE public.sales SET "totalCogs" = v_total_cogs
      WHERE id = p_id AND tenant_id = v_tenant_id;
  END IF;

  -- invoice_for_paid_named_bills (20270176): every bill of a named client
  -- gets its invoice, paid or not. Paid in full: PAID, paid_amount = total.
  IF p_shop_id IS NOT NULL
     AND (v_outstanding > 0
          OR EXISTS (SELECT 1 FROM public.clients
                      WHERE id = p_shop_id AND tenant_id = v_tenant_id)) THEN
    SELECT name INTO v_client_name FROM public.clients
      WHERE id = p_shop_id AND tenant_id = v_tenant_id;
    INSERT INTO public.invoices (
      id, tenant_id, invoice_number, client_id, client_name, sale_id,
      invoice_date, grand_total, paid_amount, payment_status, items, created_at,
      delivery_status
    ) VALUES (
      'INV-' || p_id,
      v_tenant_id,
      'INV-' || lpad((COALESCE((SELECT count(*)+1 FROM public.invoices WHERE tenant_id=v_tenant_id),1))::text, 4, '0'),
      p_shop_id,
      COALESCE(v_client_name, 'Walk-in'),
      p_id,
      p_date,
      v_total_rounded,
      v_paid,
      v_status,
      p_items,
      NOW(),
      -- A paid bill is not a delivery waiting to go out (20270176).
      CASE WHEN v_outstanding > 0 THEN 'PENDING' END
    )
    ON CONFLICT (id) DO NOTHING;
  END IF;

  -- credit_part_payment_is_a_payment (20270101)
  -- Money paid on a credit bill is a client payment. The replay that its
  -- trigger runs owns a credit bill's paid amount (oldest bill first); a
  -- paidAmount written only on the sale was wiped by the next payment and
  -- never reached the cash book. The id follows the sale, so a resend of
  -- the same sale cannot record it twice. CASH: no parameter carries the
  -- method of a part paid on a credit bill. The run with no payment also
  -- applies any advance and brings the invoice written above in line.
  IF p_payment_method = 'CREDIT' AND p_shop_id IS NOT NULL
     AND EXISTS (SELECT 1 FROM public.clients
                  WHERE id = p_shop_id AND tenant_id = v_tenant_id) THEN
    IF v_paid > 0 THEN
      INSERT INTO public.client_payments
        (id, tenant_id, client_id, amount, date, payment_method, notes, recorded_by)
      VALUES
        ('CP-' || p_id, v_tenant_id, p_shop_id, v_paid,
         COALESCE(NULLIF(p_date, ''), to_char(now() AT TIME ZONE 'Asia/Kolkata', 'YYYY-MM-DD')),
         'CASH', 'Paid on bill ' || p_id, p_user_id::text)
      ON CONFLICT (id) DO NOTHING;
    END IF;
    IF v_paid <= 0 OR NOT FOUND THEN
      PERFORM public._fifo_replay_client_payments(v_tenant_id, p_shop_id);
    END IF;
  END IF;
END;
$function$
