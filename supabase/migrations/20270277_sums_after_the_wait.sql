-- ============================================================================
-- A stock total, a customer balance and a changed cost, beside another call
-- ============================================================================
--
-- GOES IN AFTER 20270262, 20270265, 20270272 and 20270274 (checked).
--
-- 1. The item's stock total and the customer's balance are sums a trigger writes. Two calls that
--    move one item in two places (a van's damaged goods beside a void or a dispatch), or two bills
--    of one customer (a return of one beside a void of the other), change different rows, so both
--    get as far as the total. The second waits there for the first, but had added up before the
--    wait: its total misses what the first one did. The rows themselves are right.
--    Now the row that holds the total is locked first, on its own, and the sum is taken after. It
--    is the lock the write took at that very place already, so nothing waits that did not before.
--    One place each, for every call that moves stock or money: sync_product_stock_sum and
--    _recalc_outstanding_for_client. record_van_damage itself is not changed.
--
-- 2. A purchase edit that changes the cost writes the new cost on the bills that sold from it,
--    after it holds the stock rows. A void holds its bill first and then the stock rows, so the two
--    locked each other out (one refused, nothing of it written). edit_purchase, edit_purchase_bill
--    and recost_purchase_batches now hold those bills first, and their customers before them, as a
--    void does. Which cost goes on which bill is not touched.
--    A bill saved in the instant between the two can still be missed: then one of them is refused,
--    as today.
--
-- Not changed: anything one call on its own writes or answers (compared row by row in the test). No
-- table, trigger or row changes: a total that is off today stays off until the item moves or the
-- customer's next bill. Each body must be the one this was written for (md5), or the whole run stops.
-- Run twice, the second run changes nothing. The one new function is not open to any login.
--
-- Undo: supabase/tests/sums_after_the_wait_undo.sql (exact; before the undo of 20270274)
-- Test: supabase/tests/sums_after_the_wait_local.sh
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
  IF (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname IN ('edit_purchase', 'void_sale', 'delete_sale')
         AND position('same_document_waits (20270274)' IN prosrc) > 0) <> 3 THEN
    RAISE EXCEPTION 'apply 20270274 first; nothing changed';
  END IF;

  FOR r IN SELECT * FROM (VALUES
    (1, '_recalc_outstanding_for_client', '1bc22ac417ff0bdff6192051dc442c14', 'db5954c61afdda112d2074e55f487621',
$was$  UPDATE public.clients
    SET outstanding_balance$was$,
$new$  -- sums_after_the_wait (20270277): the customer first, on its own. The UPDATE below locks the same
  -- row, but adds up the bills as they were before it waited for another call on this customer.
  PERFORM 1 FROM public.clients WHERE id = p_client_id AND tenant_id = p_tenant_id FOR NO KEY UPDATE;
  UPDATE public.clients
    SET outstanding_balance$new$),
    (2, 'sync_product_stock_sum', '1a73bf03177fb50a1bce4f0ba2320716', '7cbbf07d5d6c052c2e47f21f8faf5c9b',
$was$    UPDATE public.products
    SET stock = COALESCE(
$was$,
$new$    -- sums_after_the_wait (20270277): the item first, on its own. The UPDATE below locks the same
    -- row, but adds up the shelves as they were before it waited for another move of this item.
    PERFORM 1 FROM public.products WHERE id = v_product_id AND tenant_id = v_tenant_id FOR NO KEY UPDATE;

    UPDATE public.products
    SET stock = COALESCE(
$new$),
    (3, 'recost_purchase_batches', '831e1c902f32cbb44d8012b0c1ec1819', 'fc30ae221f51de5c811a09fd6f3bbc87',
$was$  UPDATE public.product_batches
    SET unit_cost = p_unit_cost, updated_at = NOW()
$was$,
$new$  -- sums_after_the_wait (20270277): the bills whose cost changes, then the items, before the batches:
  -- the order a void, an edit and a dispatch take them in.
  PERFORM public._hold_bills_of_purchases(p_tenant_id, ARRAY[p_purchase_id]);
  PERFORM 1 FROM public.products
   WHERE id IN (SELECT b.product_id FROM public.product_batches b WHERE b.purchase_id = p_purchase_id AND b.tenant_id = p_tenant_id)
   ORDER BY id COLLATE "C" FOR NO KEY UPDATE;

  UPDATE public.product_batches
    SET unit_cost = p_unit_cost, updated_at = NOW()
$new$),
    (4, 'edit_purchase', '4489a1b2a48e11d1075e1390ea46e2f7', '70187ab9e19a7d083c2935bba88bdda0',
$was$  -- same_document_waits (20270274): the stock row of the item before and after this edit, then the
$was$,
$new$  -- sums_after_the_wait (20270277): the bills that sold from this purchase, before the stock rows. A
  -- new cost is written on them below, and a void holds its bill before it asks for the stock.
  PERFORM public._hold_bills_of_purchases(p_tenant_id, ARRAY[p_purchase_id]);

  -- same_document_waits (20270274): the stock row of the item before and after this edit, then the
$new$),
    (5, 'edit_purchase_bill', '58ae277182355ccd168ece14f9accffb', '697b7e5a08488d6782c842da74165d64',
$was$  DECLARE v_lock text;
$was$,
$new$  -- sums_after_the_wait (20270277): and before the stock, the bills that sold from any of its lines
  PERFORM public._hold_bills_of_purchases(p_tenant_id, ARRAY(SELECT z.id FROM public.purchases z
    WHERE z.tenant_id = p_tenant_id AND z.bill_id = p_bill_id AND z.deleted_at IS NULL));
  DECLARE v_lock text;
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
    RAISE NOTICE '%: changed', r.fn;
  END LOOP;
END
$patch$;

CREATE OR REPLACE FUNCTION public._hold_bills_of_purchases(p_tenant_id uuid, p_purchase_ids text[])
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- sums_after_the_wait (20270277): holds the bills that sold from these purchases until the caller is
-- done, their customers first (the key of void_sale). Each kind in one order. Changes nothing.
BEGIN
  PERFORM pg_advisory_xact_lock(k.key) FROM (
    SELECT DISTINCT hashtextextended('client:' || s.tenant_id || ':' || s."shopId", 0) AS key
      FROM public.product_batches b
      JOIN public.sale_batch_consumption c ON c.batch_id = b.id
      JOIN public.sales s ON s.id = c.sale_id
     WHERE b.tenant_id = p_tenant_id AND b.purchase_id = ANY (p_purchase_ids) AND s.tenant_id = p_tenant_id AND s."shopId" IS NOT NULL
     ORDER BY 1) k;
  PERFORM 1 FROM public.sales
   WHERE tenant_id = p_tenant_id
     AND id IN (SELECT c.sale_id FROM public.product_batches b JOIN public.sale_batch_consumption c ON c.batch_id = b.id
                 WHERE b.tenant_id = p_tenant_id AND b.purchase_id = ANY (p_purchase_ids))
   ORDER BY id COLLATE "C" FOR NO KEY UPDATE;
END;
$function$;
REVOKE ALL ON FUNCTION public._hold_bills_of_purchases(uuid, text[]) FROM PUBLIC, anon, authenticated;

NOTIFY pgrst, 'reload schema';
