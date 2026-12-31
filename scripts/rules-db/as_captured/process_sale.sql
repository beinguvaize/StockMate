CREATE OR REPLACE FUNCTION public.process_sale(p_id text, p_shop_id text DEFAULT NULL::text, p_items jsonb DEFAULT '[]'::jsonb, p_total_amount numeric DEFAULT 0, p_payment_method text DEFAULT 'cash'::text, p_payment_status text DEFAULT 'PAID'::text, p_date text DEFAULT NULL::text, p_user_id uuid DEFAULT NULL::uuid, p_location_id uuid DEFAULT NULL::uuid, p_route_id text DEFAULT NULL::text, p_tenant_id uuid DEFAULT NULL::uuid, p_delivery_method text DEFAULT 'PICKUP'::text, p_source_app text DEFAULT 'WEB'::text, p_paid_amount numeric DEFAULT NULL::numeric, p_discount numeric DEFAULT 0, p_sold_at timestamp with time zone DEFAULT NULL::timestamp with time zone)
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
BEGIN
  IF p_tenant_id <> public.current_tenant_id() AND NOT public.is_global_admin() THEN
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
       AND COALESCE(v_client_owes, 0) + v_outstanding > v_credit_limit THEN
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
    delivery_method, fulfillment_status, source_app, location_id, discount, sold_at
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
         THEN p_sold_at END
  );

  IF v_fulfillment_status = 'FULFILLED' THEN
    FOR item IN SELECT * FROM jsonb_to_recordset(p_items) AS x(id TEXT, quantity NUMERIC, name TEXT) LOOP
      INSERT INTO public.inventory_balances (location_id, product_id, quantity, tenant_id)
      VALUES (v_source_location, item.id, 0, v_tenant_id)
      ON CONFLICT (location_id, product_id, tenant_id) DO NOTHING;
      UPDATE public.inventory_balances
        SET quantity = GREATEST(0, quantity - item.quantity), updated_at = NOW()
        WHERE location_id = v_source_location AND product_id = item.id AND tenant_id = v_tenant_id;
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

  IF p_shop_id IS NOT NULL AND v_outstanding > 0 THEN
    SELECT name INTO v_client_name FROM public.clients
      WHERE id = p_shop_id AND tenant_id = v_tenant_id;
    INSERT INTO public.invoices (
      id, tenant_id, invoice_number, client_id, client_name, sale_id,
      invoice_date, grand_total, paid_amount, payment_status, items, created_at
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
      NOW()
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
