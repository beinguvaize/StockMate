-- Undo of 20270277_sums_after_the_wait.sql: the five bodies byte for byte (md5), the new function
-- dropped. Before the undo of 20270274. Run the whole file in one transaction. Refuses anything else.

SET LOCAL lock_timeout = '10s';

DO $patch$
DECLARE
  r      record;
  v_oid  oid;
  v_n    int;
  v_src  text;
  v_meta text;
BEGIN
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

DROP FUNCTION IF EXISTS public._hold_bills_of_purchases(uuid, text[]);

NOTIFY pgrst, 'reload schema';
