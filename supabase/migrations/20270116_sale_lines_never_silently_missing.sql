-- A sale's missing line rows are recorded, and void/unvoid still move its stock
-- ============================================================================
--
-- Fault 13 (captured production text: write_sale_lines md5 8ba4b2f70c115f2aa58582fffa41f3c5).
-- write_sale_lines catches any error, turns it into a WARNING in the server
-- log, and lets the sale save with no sale_items rows. void_sale and
-- unvoid_sale read sale_items only, so voiding such a sale returns no stock
-- and unvoiding takes none (fixture void-02-RECORDED).
--
-- The smallest safe fix, in two parts:
--   * write_sale_lines still never blocks a sale (raising here would refuse
--     a bill at the counter, offline replays included, for a reporting
--     table), but a failure is now also written to platform_error_logs
--     (module 'sales', error_code 'SALE_LINES_NOT_SAVED', severity High,
--     the sale id in the message), where support reads errors. If that
--     insert fails too, both reasons go to the server log.
--   * void_sale and unvoid_sale fall back to the sale's items JSON when it
--     has no live line rows: the same list process_sale moved the stock by.
--     A sale that has line rows is read exactly as before.
--
-- Apply AFTER 20270113 and 20270115 (guarded on the bodies they produce
-- locally). platform_error_logs exists on production (catalog read
-- 2026-12-06; its columns and checks are in the reference).

DO $chk$
BEGIN
  IF md5(pg_get_functiondef('public.write_sale_lines(text,uuid,jsonb)'::regprocedure)) IS DISTINCT FROM '8ba4b2f70c115f2aa58582fffa41f3c5' THEN
    RAISE EXCEPTION 'write_sale_lines is not the captured definition: re-capture and re-test before applying';
  END IF;
  IF md5(pg_get_functiondef('public.void_sale(text,text,uuid)'::regprocedure)) IS DISTINCT FROM '0f60dfa5ca1b2b7fbb4e0308186479c2' THEN
    RAISE EXCEPTION 'void_sale is not the 20270113 definition: apply 20270113 first, or re-derive';
  END IF;
  IF md5(pg_get_functiondef('public.unvoid_sale(text,numeric,uuid)'::regprocedure)) IS DISTINCT FROM '8914a1aacff5f83464653ab750097741' THEN
    RAISE EXCEPTION 'unvoid_sale is not the 20270115 definition: apply 20270113 and 20270115 first, or re-derive';
  END IF;
  IF to_regclass('public.platform_error_logs') IS NULL THEN
    RAISE EXCEPTION 'platform_error_logs is missing';
  END IF;
END
$chk$;

CREATE OR REPLACE FUNCTION public.write_sale_lines(p_sale_id text, p_tenant_id uuid, p_items jsonb)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- sale_lines_never_silently_missing (20270116)
DECLARE
  v_err text;
BEGIN
  IF jsonb_typeof(p_items) IS DISTINCT FROM 'array' THEN RETURN; END IF;

  BEGIN
  DELETE FROM public.sale_items WHERE sale_id = p_sale_id;

  INSERT INTO public.sale_items
    (tenant_id, sale_id, line_no, product_id, product_name, hsn_code,
     quantity, rate, tax_rate, cess_rate,
     discount, unit, sell_unit_name, sell_qty, sell_unit_price)
  SELECT
    p_tenant_id, p_sale_id, s.ord::int,
    (SELECT p.id FROM public.products p
      WHERE p.id = (s.it->>'id') AND p.tenant_id = p_tenant_id),
    s.it->>'name',
    nullif(trim(coalesce(s.it->>'hsn', '')), ''),
    s.quantity, s.rate, s.tax_rate, s.cess_rate,
    s.discount,
    nullif(trim(coalesce(s.it->>'uqc', s.it->>'unit', '')), ''),
    nullif(trim(coalesce(s.it->>'sellUnitName', '')), ''),
    s.sell_qty, s.sell_unit_price
  FROM (
    SELECT e.ord, e.it,
      CASE WHEN (e.it->>'quantity') ~ '^[0-9]+(\.[0-9]+)?$'
           THEN (e.it->>'quantity')::numeric END AS quantity,
      CASE WHEN (e.it->>'rate') ~ '^[0-9]+(\.[0-9]+)?$'
           THEN (e.it->>'rate')::numeric END AS rate,
      CASE WHEN coalesce(e.it->>'taxRate', '0') ~ '^[0-9]+(\.[0-9]+)?$'
           THEN coalesce(e.it->>'taxRate', '0')::numeric ELSE 0 END AS tax_rate,
      CASE WHEN coalesce(e.it->>'cess', '0') ~ '^[0-9]+(\.[0-9]+)?$'
           THEN coalesce(e.it->>'cess', '0')::numeric ELSE 0 END AS cess_rate,
      CASE WHEN coalesce(e.it->>'discount', '0') ~ '^[0-9]+(\.[0-9]+)?$'
           THEN coalesce(e.it->>'discount', '0')::numeric ELSE 0 END AS discount,
      CASE WHEN (e.it->>'sellQty') ~ '^[0-9]*\.?[0-9]+$'
            AND (e.it->>'sellQty')::numeric > 0
           THEN (e.it->>'sellQty')::numeric END AS sell_qty,
      CASE WHEN (e.it->>'sellUnitPrice') ~ '^[0-9]*\.?[0-9]+$'
           THEN (e.it->>'sellUnitPrice')::numeric END AS sell_unit_price
    FROM jsonb_array_elements(p_items) WITH ORDINALITY AS e(it, ord)
  ) s
  WHERE (s.it->>'name') IS NOT NULL
    AND s.quantity IS NOT NULL
    AND s.rate     IS NOT NULL
    AND s.quantity > 0;

  INSERT INTO public.sale_item_serials (tenant_id, sale_item_id, serial)
  SELECT p_tenant_id, si.id, trim(ser.value)
    FROM jsonb_array_elements(p_items) WITH ORDINALITY AS e(it, ord)
    JOIN public.sale_items si
      ON si.sale_id = p_sale_id AND si.line_no = e.ord::int
   CROSS JOIN LATERAL jsonb_array_elements_text(
         CASE WHEN jsonb_typeof(e.it->'imeis') = 'array'
              THEN e.it->'imeis' ELSE '[]'::jsonb END) AS ser(value)
   WHERE length(trim(ser.value)) > 0
  ON CONFLICT (sale_item_id, serial) DO NOTHING;

  EXCEPTION WHEN OTHERS THEN
    v_err := SQLERRM;
    RAISE WARNING 'write_sale_lines failed for sale % (tenant %): %',
      p_sale_id, p_tenant_id, v_err;
    -- The sale is still saved (a bill is never refused for its line rows),
    -- but the failure is recorded where support sees it, instead of only in
    -- the server log. If even that fails, both reasons go to the log.
    BEGIN
      INSERT INTO public.platform_error_logs
        (tenant_id, module, action, error_code, error_message, severity, status, platform, occurred_at)
      VALUES
        (p_tenant_id, 'sales', 'write_sale_lines', 'SALE_LINES_NOT_SAVED',
         format('Sale %s was saved without its line rows: %s', p_sale_id, v_err),
         'High', 'New', 'server', now());
    EXCEPTION WHEN OTHERS THEN
      RAISE WARNING 'write_sale_lines could not record its failure for sale %: % (original: %)',
        p_sale_id, SQLERRM, v_err;
    END;
  END;
END;
$function$;

CREATE OR REPLACE FUNCTION public.void_sale(p_id text, p_reason text DEFAULT NULL::text, p_user_id uuid DEFAULT NULL::uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- void_unvoid_own_location_and_shop (20270113)
-- sale_lines_never_silently_missing (20270116)
DECLARE v_sale RECORD; v_consumption RECORD; item RECORD; v_location UUID;
BEGIN
  SELECT * INTO v_sale FROM public.sales WHERE id = p_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Sale % not found', p_id; END IF;
  -- A signed-in or anonymous caller may void only a bill of their own shop
  -- (platform admins excepted); anyone with the app's public key could call
  -- this before (20270113). auth.role() is NULL for the owner and for calls
  -- with no request (jobs, the SQL editor), which are unaffected. Same guard
  -- as PR 258's void_sale, so the two agree whichever lands first.
  IF COALESCE(auth.role(), '') IN ('anon', 'authenticated')
     AND v_sale.tenant_id IS DISTINCT FROM public.current_tenant_id()
     AND NOT COALESCE(public.is_global_admin(), false) THEN
    RAISE EXCEPTION 'Access denied';
  END IF;
  IF v_sale.voided_at IS NOT NULL THEN RETURN; END IF;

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
  DELETE FROM public.sale_batch_consumption WHERE sale_id = p_id;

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
    -- A line whose product no longer exists carries product_id NULL. It skips
    -- the inventory write -- there is no balance to adjust -- but still
    -- records the movement, which is the audit trail that matters.
    IF v_location IS NOT NULL AND item.pid IS NOT NULL THEN
      UPDATE public.inventory_balances SET quantity = quantity + item.qty, updated_at = NOW()
       WHERE location_id = v_location AND product_id = item.pid AND tenant_id = v_sale.tenant_id;
    END IF;
    INSERT INTO public.movement_log (id, date, product_id, product_name, type, quantity, reason, user_id, tenant_id)
    VALUES (gen_random_uuid()::text, to_char(NOW(), 'YYYY-MM-DD'), item.pid, item.name, 'IN', item.qty,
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
$function$;

CREATE OR REPLACE FUNCTION public.unvoid_sale(p_id text, p_paid_amount numeric DEFAULT NULL::numeric, p_user_id uuid DEFAULT NULL::uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
-- void_unvoid_own_location_and_shop (20270113)
-- unvoid_takes_batches_again (20270115)
-- sale_lines_never_silently_missing (20270116)
DECLARE
  v_sale     RECORD;
  item       RECORD;
  v_location UUID;
  v_fulfilled  boolean;
  v_remaining  numeric;
  v_batch      record;
  v_take       numeric;
  v_total_cogs numeric := 0;
BEGIN
  SELECT * INTO v_sale FROM public.sales WHERE id = p_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Sale % not found', p_id; END IF;
  -- A signed-in or anonymous caller may unvoid only a bill of their own shop
  -- (platform admins excepted); anyone with the app's public key could call
  -- this before (20270113). auth.role() is NULL for the owner and for calls
  -- with no request (jobs, the SQL editor), which are unaffected. Same guard
  -- as PR 258's void_sale, so the two agree whichever lands first.
  IF COALESCE(auth.role(), '') IN ('anon', 'authenticated')
     AND v_sale.tenant_id IS DISTINCT FROM public.current_tenant_id()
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

  v_fulfilled := COALESCE(v_sale.fulfillment_status, 'FULFILLED') = 'FULFILLED';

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
    IF v_location IS NOT NULL AND item.pid IS NOT NULL THEN
      INSERT INTO public.inventory_balances (location_id, product_id, quantity, tenant_id)
      VALUES (v_location, item.pid, 0, v_sale.tenant_id)
      ON CONFLICT (location_id, product_id, tenant_id) DO NOTHING;

      UPDATE public.inventory_balances
         SET quantity   = GREATEST(0, quantity - item.qty),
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
      item.pid, item.name, 'OUT', item.qty,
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
      v_remaining := item.qty;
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
         -- The cost of the batches just taken, as process_sale stores it.
         "totalCogs"     = CASE WHEN v_fulfilled THEN v_total_cogs ELSE "totalCogs" END
   WHERE id = p_id;
END;
$function$;
