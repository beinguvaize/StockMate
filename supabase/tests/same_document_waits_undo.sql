-- Undo of 20270274_same_document_waits.sql AND of 20270272_stock_rows_in_one_order_2.sql, together:
-- 20270272 without 20270274 is worse than neither, so there is no undo of 20270274 alone. Run the
-- whole file in one transaction. Every body goes back byte for byte (md5). Refuses anything else.
-- The second part is supabase/tests/stock_rows_in_one_order_2_undo.sql, word for word.
--
-- THE ONE ORDER to undo the set: whatever went in later (20270282, 20270279, 20270277 among them;
-- refused while one of these is in), this file (20270274 and 20270272), then
-- stock_rows_in_one_order_undo.sql (20270265), then first_stock_at_once_undo.sql (20270262).

SET LOCAL lock_timeout = '10s';

DO $patch$
DECLARE
  r      record;
  v_oid  oid;
  v_n    int;
  v_src  text;
  v_meta text;
BEGIN
  -- 20270279 stands on the locks taken here
  IF EXISTS (SELECT 1 FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND position('one_invoice_per_bill (20270279)' IN prosrc) > 0) THEN
    RAISE EXCEPTION '20270279 is still in: undo it first; nothing changed';
  END IF;
  IF position('stock_rows_in_one_order (20270272)' IN (SELECT prosrc FROM pg_proc WHERE oid = to_regproc('public.process_purchase'))) = 0 THEN
    RAISE NOTICE '20270274 and 20270272 are undone already';
    RETURN;
  END IF;

  FOR r IN SELECT * FROM (VALUES
    (1, 'void_sale', '2e38fa81c95a46cdf63d5a7dc6670f5d', 'b5dda49a261e311da9f17c328542e087',
$was$  IF v_sale.voided_at IS NOT NULL THEN RETURN; END IF;
$was$,
$new$  -- same_document_waits (20270274): the bill is held from here and read again, so a second void, an
  -- edit, a dispatch or a return of this bill that was running has finished, and is seen below.
  -- Its customer first: voiding one bill spreads that customer's payments over the others again.
  PERFORM pg_advisory_xact_lock(hashtextextended('client:' || v_sale.tenant_id || ':' || v_sale."shopId", 0));
  SELECT * INTO v_sale FROM public.sales WHERE id = v_sale.id FOR NO KEY UPDATE;
  IF v_sale.voided_at IS NOT NULL THEN RETURN; END IF;
$new$),
    (2, 'unvoid_sale', '87ca7c2a6bcff2fa15d0f19d00e032b0', 'cf95ca402cdef6813df0aac7370cfc0b',
$was$  IF v_sale.voided_at IS NULL THEN
$was$,
$new$  -- same_document_waits (20270274): the bill is held from here and read again, so a second unvoid or
  -- a void of this bill that was running has finished, and is seen below.
  -- Its customer first: voiding one bill spreads that customer's payments over the others again.
  PERFORM pg_advisory_xact_lock(hashtextextended('client:' || v_sale.tenant_id || ':' || v_sale."shopId", 0));
  SELECT * INTO v_sale FROM public.sales WHERE id = v_sale.id FOR NO KEY UPDATE;
  IF v_sale.voided_at IS NULL THEN
$new$),
    (3, 'reverse_sales_return', '72863e6b7a9850705e47baa0cae394e6', 'faf2a749cb6bfbc2ee043651354ba60a',
$was$  -- A voided bill did not bring back the units this return put back
$was$,
$new$  -- same_document_waits (20270274): the bill, then the return, are held from here and the return is
  -- read again: undone by another call in the meantime, it is not there to undo a second time.
  -- The bill's customer before the bill, as in void_sale.
  PERFORM pg_advisory_xact_lock(hashtextextended('client:' || s.tenant_id || ':' || s."shopId", 0))
     FROM public.sales s WHERE s.id = v_ret.sale_id AND s.tenant_id = p_tenant_id;
  PERFORM 1 FROM public.sales WHERE id = v_ret.sale_id AND tenant_id = p_tenant_id FOR NO KEY UPDATE;
  SELECT * INTO v_ret FROM public.sales_returns WHERE id = p_return_id AND tenant_id = p_tenant_id FOR UPDATE;
  IF v_ret.id IS NULL THEN RAISE EXCEPTION 'Return % not found', p_return_id; END IF;

  -- A voided bill did not bring back the units this return put back
$new$),
    (4, 'complete_production_order', '8a031dbb7a2b3df8e94132f184ab6d00', '959b20d7e3d8ddc1d07105e2127122f3',
$was$   WHERE id = p_order_id AND tenant_id = p_tenant_id;
$was$,
$new$   WHERE id = p_order_id AND tenant_id = p_tenant_id
   FOR UPDATE;   -- same_document_waits (20270274): a second call waits, then finds it completed
$new$),
    (5, 'process_sales_return', 'ac74164e0a222d442dbcd7600b071179', '973226504d91c48160ced9aa29885a2f',
$was$    IF v_ql_found THEN
$was$,
$new$    IF v_ql_found THEN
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
$new$),
    (6, 'process_purchase_return', '1a2f4e9092c04127b960ab2d9f55b321', 'edbb4071c5f6f6970a3ae7b0d2c82b8b',
$was$  IF v_target_location IS NULL THEN
$was$,
$new$  -- same_document_waits (20270274): the purchase the goods came on is held first. A delete or an
  -- edit of it that was running has finished, and the next one finds this return.
  PERFORM 1 FROM public.purchases WHERE id = p_purchase_id AND tenant_id = p_tenant_id FOR NO KEY UPDATE;

  IF v_target_location IS NULL THEN
$new$),
    (7, 'delete_purchase', '1c5feed90d8044efaff87877450ab387', '0fb44545256d35af66ea12cff6ca1ca6',
$was$  SELECT * INTO v_first FROM public.purchases
$was$,
$new$  -- same_document_waits (20270274): every line of the bill by its id, then the stock row of every
  -- item on it and the item, in the sale's order (20270262), before anything is checked: a
  -- return, a sale or a write-off of these goods that was running is seen by the checks below.
  PERFORM 1 FROM public.purchases z
   WHERE z.tenant_id = p_tenant_id
     AND (z.id = p_purchase_id OR z.bill_id = (SELECT f.bill_id FROM public.purchases f WHERE f.id = p_purchase_id AND f.tenant_id = p_tenant_id))
   ORDER BY z.id COLLATE "C" FOR UPDATE;
  DECLARE v_lock text;
  BEGIN
    FOR v_lock IN 
      SELECT z.linked_product_id FROM public.purchases z
       WHERE z.tenant_id = p_tenant_id
         AND (z.id = p_purchase_id OR z.bill_id = (SELECT f.bill_id FROM public.purchases f WHERE f.id = p_purchase_id AND f.tenant_id = p_tenant_id))
         AND z.linked_product_id IS NOT NULL AND z.deleted_at IS NULL
       GROUP BY 1 ORDER BY z.linked_product_id COLLATE "C" LOOP
      PERFORM 1 FROM public.inventory_balances
        WHERE product_id = v_lock AND location_id::text IN (SELECT b.warehouse_id::text FROM public.product_batches b WHERE b.tenant_id = p_tenant_id AND b.product_id = v_lock AND b.purchase_id IS NOT NULL
              UNION ALL (SELECT id::text FROM public.inventory_locations WHERE tenant_id = p_tenant_id AND type = 'WAREHOUSE' LIMIT 1))
        ORDER BY location_id FOR UPDATE;
      PERFORM 1 FROM public.products WHERE id = v_lock FOR NO KEY UPDATE;
    END LOOP;
  END;

  SELECT * INTO v_first FROM public.purchases
$new$),
    (8, 'edit_purchase_bill', '556345d17ff2d7b999bd3ee2df70a947', '58ae277182355ccd168ece14f9accffb',
$was$  -- Lock the bill's rows so a concurrent settle or edit cannot interleave.
$was$,
$new$  -- same_document_waits (20270274): every line of the bill by its id, then the stock row of every
  -- item on it now or after this edit and the item, in the sale's order (20270262).
  PERFORM 1 FROM public.purchases z
   WHERE z.tenant_id = p_tenant_id AND z.bill_id = p_bill_id AND z.deleted_at IS NULL
   ORDER BY z.id COLLATE "C" FOR UPDATE;
  DECLARE v_lock text;
  BEGIN
    FOR v_lock IN 
      SELECT x.id FROM (
        SELECT z.linked_product_id AS id FROM public.purchases z WHERE z.tenant_id = p_tenant_id AND z.bill_id = p_bill_id AND z.deleted_at IS NULL
        UNION ALL
        SELECT e ->> 'product_id' FROM jsonb_array_elements(p_lines) e
      ) x WHERE x.id IS NOT NULL GROUP BY x.id ORDER BY x.id COLLATE "C" LOOP
      PERFORM 1 FROM public.inventory_balances
        WHERE product_id = v_lock AND location_id::text IN (SELECT b.warehouse_id::text FROM public.product_batches b WHERE b.tenant_id = p_tenant_id AND b.purchase_id IN (SELECT z.id FROM public.purchases z WHERE z.tenant_id = p_tenant_id AND z.bill_id = p_bill_id)
              UNION ALL (SELECT id::text FROM public.inventory_locations WHERE tenant_id = p_tenant_id AND type = 'WAREHOUSE' LIMIT 1))
        ORDER BY location_id FOR UPDATE;
      PERFORM 1 FROM public.products WHERE id = v_lock FOR NO KEY UPDATE;
    END LOOP;
  END;

  -- Lock the bill's rows so a concurrent settle or edit cannot interleave.
$new$),
    (9, 'edit_purchase', '1c79a08cf0706e77f5af764c9bf029d5', '4489a1b2a48e11d1075e1390ea46e2f7',
$was$  v_qty_delta := COALESCE(p_quantity,0) - COALESCE(v_old_qty,0);
$was$,
$new$  -- same_document_waits (20270274): the stock row of the item before and after this edit, then the
  -- item, in the sale's order (20270262) and before the batch.
  DECLARE v_lock text;
  BEGIN
    FOR v_lock IN SELECT x.id FROM unnest(ARRAY[v_old_product, p_product_id]) x(id)
                   WHERE x.id IS NOT NULL GROUP BY x.id ORDER BY x.id COLLATE "C" LOOP
      PERFORM 1 FROM public.inventory_balances
        WHERE product_id = v_lock AND location_id::text IN (SELECT b.warehouse_id::text FROM public.product_batches b WHERE b.tenant_id = p_tenant_id AND b.purchase_id = p_purchase_id
              UNION ALL (SELECT id::text FROM public.inventory_locations WHERE tenant_id = p_tenant_id AND type = 'WAREHOUSE' LIMIT 1))
        ORDER BY location_id FOR UPDATE;
      PERFORM 1 FROM public.products WHERE id = v_lock FOR NO KEY UPDATE;
    END LOOP;
  END;

  v_qty_delta := COALESCE(p_quantity,0) - COALESCE(v_old_qty,0);
$new$),
    (10, 'write_off_batch', '992959b6511fb4f625c7d396798cd912', 'f2bdf7695aa257f948d8b841e7627504',
$was$  SELECT product_id, qty_remaining, unit_cost, warehouse_id
$was$,
$new$  -- same_document_waits (20270274): the item's stock row, then the item, before the batch, as a
  -- sale (20270262) and a purchase return (20270272) take them.
  DECLARE v_lock text;
  BEGIN
    FOR v_lock IN SELECT b.product_id FROM public.product_batches b WHERE b.id = p_batch_id::uuid AND b.tenant_id = p_tenant_id LOOP
      PERFORM 1 FROM public.inventory_balances
        WHERE product_id = v_lock AND location_id::text IN (SELECT b.warehouse_id::text FROM public.product_batches b WHERE b.tenant_id = p_tenant_id AND b.id = p_batch_id::uuid
              UNION ALL (SELECT id::text FROM public.inventory_locations WHERE tenant_id = p_tenant_id AND type = 'WAREHOUSE' LIMIT 1))
        ORDER BY location_id FOR UPDATE;
      PERFORM 1 FROM public.products WHERE id = v_lock FOR NO KEY UPDATE;
    END LOOP;
  END;

  SELECT product_id, qty_remaining, unit_cost, warehouse_id
$new$),
    (11, 'edit_sale', '27b7f87c18b2e572f47e43004303ccc8', '2ff6377c91c2b1418f82a4c5c08f9530',
$was$  IF EXISTS (SELECT 1 FROM public.sales_returns WHERE sale_id = p_id AND tenant_id = v_tenant_id) THEN
$was$,
$new$  -- same_document_waits (20270274): a void that was running has finished. A voided bill has given its
  -- goods back; an edit would take them again and post its money again. (The voided-bill rule.)
  IF v_sale.voided_at IS NOT NULL THEN
    RAISE EXCEPTION USING
      MESSAGE = 'This bill is cancelled. Restore it first, then edit.',
      HINT    = 'BILL_NOT_LIVE';
  END IF;

  IF EXISTS (SELECT 1 FROM public.sales_returns WHERE sale_id = p_id AND tenant_id = v_tenant_id) THEN
$new$),
    (12, 'delete_sale', 'ea1e0c20fecac9a31ab3e82a7e01171a', '7f890d7c0fab7b92bbaa41b8918785c5',
$was$  SELECT id, tenant_id, deleted_at, invoice_id INTO v_sale
$was$,
$new$  -- same_document_waits (20270274): the bill's customer before the bill, as in void_sale, which this
  -- calls below: a void of the same bill at the same instant held the customer and waited for the bill.
  PERFORM pg_advisory_xact_lock(hashtextextended('client:' || s.tenant_id || ':' || s."shopId", 0))
     FROM public.sales s WHERE s.id = p_id AND s.tenant_id = p_tenant_id;

  SELECT id, tenant_id, deleted_at, invoice_id INTO v_sale
$new$)
  ) f(n, fn, before, after, was, becomes) ORDER BY n LOOP
    SELECT count(*), min(oid::bigint)::oid INTO v_n, v_oid FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = r.fn;
    IF v_n <> 1 THEN
      RAISE EXCEPTION '% has % versions here, not one; nothing changed', r.fn, v_n;
    END IF;
    SELECT prosrc, concat_ws('|', proowner, proacl, provolatile, prosecdef, proconfig, pg_get_function_arguments(oid))
      INTO v_src, v_meta FROM pg_proc WHERE oid = v_oid;
    IF md5(v_src) = r.before THEN
      RAISE NOTICE '%: already as before', r.fn;
      CONTINUE;
    END IF;
    IF md5(v_src) <> r.after THEN
      RAISE EXCEPTION '% is not the body this was written for (md5 %); nothing changed', r.fn, md5(v_src);
    END IF;
    EXECUTE replace(pg_get_functiondef(v_oid), r.becomes, r.was);
    IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_oid) <> r.before THEN
      RAISE EXCEPTION '%: more than the one part changed', r.fn;
    END IF;
    IF (SELECT concat_ws('|', proowner, proacl, provolatile, prosecdef, proconfig, pg_get_function_arguments(oid)) FROM pg_proc WHERE oid = v_oid) IS DISTINCT FROM v_meta
       OR (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = r.fn) <> 1 THEN
      RAISE EXCEPTION '%: owner, grants, settings or signature changed', r.fn;
    END IF;
    RAISE NOTICE '%: as before', r.fn;
  END LOOP;
END
$patch$;

-- Undo 20270272: the six bodies back as they were, exactly (md5). Undo this one before 20270265.
SET LOCAL lock_timeout = '10s';

DO $patch$
DECLARE
  r      record;
  v_oid  oid;
  v_n    int;
  v_src  text;
  v_now  text;
  v_meta text;
BEGIN
  FOR r IN SELECT * FROM (VALUES
    (1, 'process_purchase', '85d51ed69a2d3c7d1738c8d7a7b7b2f7',
$was$  -- stock_rows_in_one_order (20270272): the item's stock row, then the item, before the line, its
  -- batch and the cost: a sale's order (20270262). The row is made at 0 when it has none.
  IF p_product_id IS NOT NULL THEN
    INSERT INTO public.inventory_balances (location_id, product_id, quantity, tenant_id)
    SELECT v_target_location, p.id, 0, v_tenant_id FROM public.products p
     WHERE p.id = p_product_id AND v_target_location IS NOT NULL AND p_quantity >= 0 ON CONFLICT DO NOTHING;
    PERFORM 1 FROM public.inventory_balances WHERE location_id = v_target_location AND product_id = p_product_id FOR UPDATE;
    PERFORM 1 FROM public.products WHERE id = p_product_id FOR NO KEY UPDATE;
  END IF;

  -- product_id dropped from this INSERT: linked_product_id is the only
$was$,
$new$  -- product_id dropped from this INSERT: linked_product_id is the only
$new$),
    (2, 'process_purchase_return', '44e36f0fa3bef5b1647e7556e773c753',
$was$  -- stock_rows_in_one_order (20270272): the item's stock row, then the item, before its batches.
  PERFORM 1 FROM public.inventory_balances WHERE location_id = v_target_location AND product_id = p_product_id FOR UPDATE;
  PERFORM 1 FROM public.products WHERE id = p_product_id FOR NO KEY UPDATE;

  -- ── Batches ───────────────────────────────────────────────────────────────
$was$,
$new$  -- ── Batches ───────────────────────────────────────────────────────────────
$new$),
    (3, 'void_sale', '6493f0a759db5005d7aa8da444c21296',
$was$  -- stock_rows_in_one_order (20270272): the stock row of every item on the bill, then the item, in
  -- the sale's order (20270262) and before their batches. Nothing is counted and no row is made here.
  DECLARE v_lock text;
  BEGIN
    FOR v_lock IN
      SELECT z.id FROM (
        SELECT si.product_id AS id FROM public.sale_items si WHERE si.sale_id = p_id
        UNION ALL
        SELECT x.id FROM jsonb_to_recordset(CASE WHEN jsonb_typeof(v_sale.items) = 'array' THEN v_sale.items ELSE '[]'::jsonb END) AS x(id TEXT)
        UNION ALL
        SELECT c.product_id FROM public.sale_batch_consumption c WHERE c.sale_id = p_id
      ) z WHERE z.id IS NOT NULL GROUP BY z.id ORDER BY z.id COLLATE "C" LOOP
      PERFORM 1 FROM public.inventory_balances WHERE location_id = v_location AND product_id = v_lock FOR UPDATE;
      PERFORM 1 FROM public.products WHERE id = v_lock FOR NO KEY UPDATE;
    END LOOP;
  END;

  FOR v_consumption IN SELECT * FROM public.sale_batch_consumption WHERE sale_id = p_id LOOP
$was$,
$new$  FOR v_consumption IN SELECT * FROM public.sale_batch_consumption WHERE sale_id = p_id LOOP
$new$),
    (4, 'unvoid_sale', 'bc595af2d54eba0b6845591b598b6389',
$was$  -- stock_rows_in_one_order (20270272): the stock row of every item on the bill, then the item, in
  -- the sale's order (20270262) and before their batches. Nothing is counted here. A row is made at
  -- 0 only where the lines below make one: not for an item a return already put back whole.
  IF v_sale.fulfillment_status IS DISTINCT FROM 'PENDING_DISPATCH' THEN
    DECLARE v_lock text; v_new boolean;
    BEGIN
      FOR v_lock, v_new IN
        SELECT z.id, SUM(z.qty) > COALESCE((v_returned->>z.id)::numeric, 0) OR MIN(z.qty) <= 0 FROM (
          SELECT si.product_id AS id, COALESCE(si.quantity, 0) AS qty FROM public.sale_items si
           WHERE si.sale_id = p_id AND si.deleted_at IS NULL
          UNION ALL
          SELECT x.id, x.quantity
            FROM jsonb_to_recordset(CASE WHEN jsonb_typeof(v_sale.items) = 'array' THEN v_sale.items ELSE '[]'::jsonb END) AS x(id TEXT, quantity NUMERIC)
           WHERE COALESCE(x.quantity, 0) > 0
             AND NOT EXISTS (SELECT 1 FROM public.sale_items s2 WHERE s2.sale_id = p_id AND s2.deleted_at IS NULL)
        ) z WHERE z.id IS NOT NULL GROUP BY z.id ORDER BY z.id COLLATE "C" LOOP
        IF v_new AND v_location IS NOT NULL THEN
          INSERT INTO public.inventory_balances (location_id, product_id, quantity, tenant_id)
          SELECT v_location, p.id, 0, v_sale.tenant_id FROM public.products p WHERE p.id = v_lock ON CONFLICT DO NOTHING;
        END IF;
        PERFORM 1 FROM public.inventory_balances WHERE location_id = v_location AND product_id = v_lock FOR UPDATE;
        PERFORM 1 FROM public.products WHERE id = v_lock FOR NO KEY UPDATE;
      END LOOP;
    END;
  END IF;

  FOR item IN
$was$,
$new$  FOR item IN
$new$),
    (5, 'reverse_sales_return', 'f810baeac8c50f1b6851215492699b53',
$was$  -- stock_rows_in_one_order (20270272): the stock row of every item the return touched, then the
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
$was$,
$new$  -- Stock leaves again.
$new$),
    (6, 'complete_production_order', '6f57bd910b4cdae15e6869403aaddf43',
$was$          v_mat.qty_consumed, v_avail));
    END IF;
  END LOOP;

  -- stock_rows_in_one_order (20270272): the stock row of every raw material and of what is made, at
  -- the place adjust_inventory_atomic picks, then the item, in the sale's order (20270262). Nothing
  -- is counted here. A row is made at 0 only for what is made, when it has none.
  DECLARE v_lock text; v_new boolean; v_at uuid;
  BEGIN
    SELECT id INTO v_at FROM public.inventory_locations WHERE tenant_id = p_tenant_id AND type = 'WAREHOUSE' LIMIT 1;
    v_at := COALESCE(v_at, '00000000-0000-0000-0000-000000000001');
    FOR v_lock, v_new IN
      SELECT z.id, bool_and(z.is_new) FROM (
        SELECT m.raw_product_id AS id, false AS is_new FROM public.production_order_materials m WHERE m.production_order_id = p_order_id
        UNION ALL
        SELECT v_order.finished_product_id, true
      ) z WHERE z.id IS NOT NULL GROUP BY z.id ORDER BY z.id COLLATE "C" LOOP
      IF v_new THEN
        INSERT INTO public.inventory_balances (location_id, product_id, quantity, tenant_id)
        SELECT v_at, p.id, 0, p_tenant_id FROM public.products p WHERE p.id = v_lock ON CONFLICT DO NOTHING;
      END IF;
      PERFORM 1 FROM public.inventory_balances WHERE location_id = v_at AND product_id = v_lock FOR UPDATE;
      PERFORM 1 FROM public.products WHERE id = v_lock FOR NO KEY UPDATE;
    END LOOP;
  END;

$was$,
$new$          v_mat.qty_consumed, v_avail));
    END IF;
  END LOOP;

$new$)
  ) f(n, fn, live, was, becomes) ORDER BY n LOOP
    SELECT count(*), min(oid::bigint)::oid INTO v_n, v_oid FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = r.fn;
    IF v_n <> 1 THEN
      RAISE EXCEPTION '% has % versions here, not one; nothing changed', r.fn, v_n;
    END IF;
    SELECT prosrc, concat_ws('|', proowner, proacl, provolatile, prosecdef, proconfig, pg_get_function_arguments(oid))
      INTO v_src, v_meta FROM pg_proc WHERE oid = v_oid;
    IF md5(v_src) = r.live THEN
      RAISE NOTICE '%: already as it was', r.fn;
      CONTINUE;
    END IF;
    IF md5(replace(v_src, r.was, r.becomes)) <> r.live THEN
      RAISE EXCEPTION '% is not the body 20270272 left (md5 %); nothing changed', r.fn, md5(v_src);
    END IF;
    EXECUTE replace(pg_get_functiondef(v_oid), r.was, r.becomes);
    SELECT prosrc INTO v_now FROM pg_proc WHERE oid = v_oid;
    IF v_now IS DISTINCT FROM replace(v_src, r.was, r.becomes) OR v_now = v_src THEN
      RAISE EXCEPTION '%: more than the one part changed', r.fn;
    END IF;
    IF (SELECT concat_ws('|', proowner, proacl, provolatile, prosecdef, proconfig, pg_get_function_arguments(oid)) FROM pg_proc WHERE oid = v_oid) IS DISTINCT FROM v_meta
       OR (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = r.fn) <> 1 THEN
      RAISE EXCEPTION '%: owner, grants, settings or signature changed', r.fn;
    END IF;
    RAISE NOTICE '%: as it was', r.fn;
  END LOOP;
END
$patch$;

NOTIFY pgrst, 'reload schema';
