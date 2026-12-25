-- ============================================================================
-- The same bill, return, purchase or production order twice at once is done once
-- ============================================================================
--
-- APPLY 20270262, 20270265, 20270272 AND THIS FILE TOGETHER, in that order, NEVER FEWER.
-- 20270272 without this one makes the fault below worse: two voids of one bill at once then
-- put the units on the shelf twice but on the batches once, so the two no longer agree.
--
-- These functions read a document's status without holding the document. Two calls at the
-- same instant (a double tap, a resend, two people) both read "not done yet", and both
-- moved the stock:
--
--   void_sale                   the bill's units back on the shelf twice
--   unvoid_sale                 taken off it twice
--   reverse_sales_return        the returned units taken off twice; beside a void of the
--                               bill, taken off after the void had left them out
--   complete_production_order   the materials used twice
--   process_sales_return        beside a void of its bill: the units back twice
--   process_purchase_return     beside a delete of that purchase: the goods taken out twice
--
-- The rule: whatever changes a document, or something that hangs off it, holds the ROOT
-- document first: the bill for its returns and their undo; the purchase for its returns, its
-- edits and its delete. Root before child, then the status is read again. The second call
-- waits for the first, then answers what it always answers when the thing is already done:
-- void_sale does nothing, unvoid_sale sees a live bill, reverse_sales_return says the return
-- is not found, complete_production_order says it is already completed, a purchase return
-- finds no units left, a delete says goods were returned.
--
-- The order of locks: the bill's customer, the document (the lines of a purchase bill by
-- their id), the stock rows and items in the sale's order (20270262), the batches, the
-- supplier. edit_sale and dispatch_sale already hold the bill before the stock rows. The
-- customer is an advisory lock with the key 20270233 and 20270237 (not applied) use, so
-- two voids for one customer take turns: voiding a credit bill spreads that customer's
-- payments over the other bills again, which another void may be holding.
--
-- delete_purchase, edit_purchase, edit_purchase_bill and write_off_batch already held their
-- document or batch, but took the stock rows after it in their own order: two purchase bills
-- with the same items, or a write-off beside a purchase return, locked each other out (one is
-- refused, nothing of it is written). They now take the stock rows first and in that order.
--
-- delete_sale held the bill and then called void_sale, which takes the customer first: a delete
-- and a void of one customer bill at once locked each other out. It takes the customer first too.
--
-- ONE CHANGE a single call can see: edit_sale refuses a voided bill ("This bill is cancelled.
-- Restore it first, then edit.", hint BILL_NOT_LIVE), the words and the rule of 20270234 (not
-- applied). Until now a void and an edit of one bill at the same instant deadlocked, so one was
-- refused; now they take turns, and an edit after the void would take the goods a second time.
--
-- Not changed: anything else one call on its own writes or answers (compared row by row in
-- the test). Same signatures, CREATE OR REPLACE: owner, grants, SECURITY DEFINER, volatility
-- and settings are checked. Each body must be the one this was written for (md5), or the
-- whole run stops. Run twice, the second run changes nothing. No table, trigger or row
-- changes: stock that an earlier double call moved stays as it is.
--
-- Undo: supabase/tests/same_document_waits_undo.sql. It undoes this one AND 20270272, in one
--       go, so that 20270272 is never left alone. THE ONE ORDER: that file, then
--       stock_rows_in_one_order_undo.sql (20270265), then first_stock_at_once_undo.sql (20270262).
--       20270272's own undo refuses while this one is in.
-- Test: supabase/tests/same_document_waits_local.sh
-- ============================================================================

SET LOCAL lock_timeout = '10s';

DO $patch$
DECLARE
  r      record;
  v_oid  oid;
  v_n    int;
  v_src  text;
  v_meta text;
BEGIN
  IF (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname IN ('void_sale', 'unvoid_sale', 'reverse_sales_return', 'complete_production_order')
         AND position('stock_rows_in_one_order (20270272)' IN prosrc) > 0) <> 4 THEN
    RAISE EXCEPTION 'apply 20270272 first; nothing changed';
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
    IF md5(v_src) = r.after THEN
      RAISE NOTICE '%: already has it', r.fn;
      CONTINUE;
    END IF;
    IF md5(v_src) <> r.before THEN
      RAISE EXCEPTION '% is not the body this was written for (md5 %); nothing changed', r.fn, md5(v_src);
    END IF;
    EXECUTE replace(pg_get_functiondef(v_oid), r.was, r.becomes);
    IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_oid) <> r.after THEN
      RAISE EXCEPTION '%: more than the one part changed', r.fn;
    END IF;
    IF (SELECT concat_ws('|', proowner, proacl, provolatile, prosecdef, proconfig, pg_get_function_arguments(oid)) FROM pg_proc WHERE oid = v_oid) IS DISTINCT FROM v_meta
       OR (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = r.fn) <> 1 THEN
      RAISE EXCEPTION '%: owner, grants, settings or signature changed', r.fn;
    END IF;
    RAISE NOTICE '%: held first', r.fn;
  END LOOP;
END
$patch$;

NOTIFY pgrst, 'reload schema';
