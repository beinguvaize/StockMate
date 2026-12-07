-- Production's text of void_sale, unvoid_sale, process_sales_return,
-- reverse_sales_return (and get_pl_ranged, below), read with pg_get_functiondef on 2026-12-06 (after
-- 20270113-20270117 and the in-place shop-check rewrites of 20270141 /
-- 20270146, which have no literal body in the repo). run.sh loads this in
-- both modes after applied-migrations.txt, so the harness holds what
-- production holds; applied_md5.sql records the md5 each must hash to.
-- Delete this file when the reference is re-captured.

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
     AND NOT COALESCE(v_sale.tenant_id = public.current_tenant_id(), false)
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
     AND NOT COALESCE(v_sale.tenant_id = public.current_tenant_id(), false)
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
  IF NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin() THEN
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
  IF NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin() THEN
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

-- get_pl_ranged: production's text on 2026-12-07 (its access check was
-- rewritten in place after the reference was captured). For 20270167.
CREATE OR REPLACE FUNCTION public.get_pl_ranged(p_tenant_id uuid, p_from date, p_to date)
 RETURNS TABLE(revenue_net numeric, output_gst numeric, cogs numeric, returns_total numeric, expenses numeric, gross_profit numeric, net_profit numeric)
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
DECLARE v_tax_mode text;
BEGIN
  IF NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Access denied';
  END IF;
  SELECT COALESCE(tax_mode,'EXCLUSIVE') INTO v_tax_mode
    FROM public.business_profile WHERE tenant_id = p_tenant_id;

  RETURN QUERY
  WITH sale_gst AS (
    -- The GST rule is NOT restated here any more; it is called. The join to
    -- sale_items and the GROUP BY went with it.
    SELECT sr.id, sr.gross, sr.ic,
           public.sale_gst_amount(sr.id, v_tax_mode, sr.gross) AS ig
    FROM (
      SELECT s.id, s."totalAmount" AS gross, COALESCE(s."totalCogs",0) AS ic
      FROM public.sales s
      WHERE s.tenant_id = p_tenant_id AND s.deleted_at IS NULL
        AND s.voided_at IS NULL
        -- Identical to gl_post_sales's exclusion set. Keep them the same.
        AND upper(COALESCE(s.status,''))          NOT IN ('VOIDED','VOID','CANCELLED','FAILED','REFUNDED')
        AND upper(COALESCE(s."paymentStatus",'')) NOT IN ('VOIDED','VOID','CANCELLED','FAILED','REFUNDED')
        AND s.date::date BETWEEN p_from AND p_to
    ) sr
  ),
  agg AS (
    SELECT COALESCE(SUM(gross),0) AS rev_gross,
           COALESCE(SUM(ig),0)    AS tgst,
           -- In full. Was ic * (gross - ig) / gross.
           COALESCE(SUM(ic),0)    AS tcogs
    FROM sale_gst
  ),
  ret AS (
    SELECT COALESCE(SUM(rg.gross),0) AS tret_gross,
           COALESCE(SUM(rg.rgst),0)  AS tret_gst,
           -- In full. Was rcogs * (gross - rgst) / gross.
           COALESCE(SUM(rg.rcogs),0) AS tret_cogs
    FROM (
      SELECT r.id, r.total_amount AS gross,
        public.sales_return_gst_amount(r.id, p_tenant_id, v_tax_mode, r.total_amount) AS rgst,
        (SELECT COALESCE(SUM(si.quantity * COALESCE(si.cost_price,0)), 0)
           FROM public.sales_return_items si
          WHERE si.return_id = r.id AND si.deleted_at IS NULL) AS rcogs
      FROM public.sales_returns r
      -- The ledger drops a deleted return's journal; the P&L must drop the
      -- return. Same rows excluded on both surfaces.
      WHERE r.tenant_id = p_tenant_id AND r.deleted_at IS NULL
        AND r.date::date BETWEEN p_from AND p_to
    ) rg
  ),
  exp AS (
    SELECT COALESCE(SUM(amount),0) AS texp
    FROM public.expenses
    WHERE tenant_id = p_tenant_id AND deleted_at IS NULL
      AND COALESCE(exclude_from_pl, false) = false
      AND date::date BETWEEN p_from AND p_to
  )
  SELECT
    ROUND(a.rev_gross - a.tgst - (r.tret_gross - r.tret_gst), 2),
    ROUND(a.tgst - r.tret_gst, 2),
    ROUND(a.tcogs - r.tret_cogs, 2),
    ROUND(r.tret_gross, 2),
    ROUND(e.texp, 2),
    ROUND((a.rev_gross - a.tgst - (r.tret_gross - r.tret_gst)) - (a.tcogs - r.tret_cogs), 2),
    ROUND((a.rev_gross - a.tgst - (r.tret_gross - r.tret_gst)) - (a.tcogs - r.tret_cogs) - e.texp, 2)
  FROM agg a, ret r, exp e;
END;
$function$;

-- Fails the load unless each body hashes to production's.
DO $p$
DECLARE r record;
BEGIN
  FOR r IN SELECT * FROM (VALUES
      ('void_sale',            'public.void_sale(text,text,uuid)',                                                  '122cd14ae4d8e8d98e9cacf1d807650e'),
      ('unvoid_sale',          'public.unvoid_sale(text,numeric,uuid)',                                             'd127eab83a74497209cea9b456aa06f1'),
      ('process_sales_return', 'public.process_sales_return(text,uuid,text,text,text,text,jsonb,numeric,text,date)', '2fa8dd4f4dbaadcd9ea70f09e54bf5a7'),
      ('reverse_sales_return', 'public.reverse_sales_return(text,uuid)',                                            '15db9dbb407c99414ed6b640d3470d76'),
      ('get_pl_ranged',        'public.get_pl_ranged(uuid,date,date)',                                              'e9d0b5611e9b9b0f2d1f3ba18700b1b5')) v(n, sig, m) LOOP
    IF md5(pg_get_functiondef(r.sig::regprocedure)) IS DISTINCT FROM r.m THEN
      RAISE EXCEPTION 'prod_today.sql: % does not hash to production (%), got %', r.n, r.m, md5(pg_get_functiondef(r.sig::regprocedure));
    END IF;
  END LOOP;
END
$p$;
