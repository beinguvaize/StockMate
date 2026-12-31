CREATE OR REPLACE FUNCTION public.delete_purchase(p_tenant_id uuid, p_purchase_id text, p_whole_bill boolean DEFAULT true)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- delete_purchase (20270136)
DECLARE
  v_first   public.purchases;
  v_ids     text[];
  v_line    public.purchases;
  v_batch   record;
  v_loc     uuid;
  v_have    numeric;
  v_n       int;
  v_sum     numeric;
  v_name    text;
  v_added   numeric;
  v_legacy  boolean := false;
  v_stock   jsonb := '[]'::jsonb;
  v_user    text := (auth.uid())::text;
BEGIN
  IF NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Access denied';
  END IF;

  IF COALESCE(auth.role(), '') IN ('anon', 'authenticated')
     AND NOT public.caller_may('purchases', 'edit') THEN
    RAISE EXCEPTION USING
      MESSAGE = 'You do not have permission to delete purchases. Ask the shop owner to give you Purchases edit rights.',
      HINT    = 'BILL_DELETE_NOT_ALLOWED';
  END IF;

  SELECT * INTO v_first FROM public.purchases
   WHERE id = p_purchase_id AND tenant_id = p_tenant_id
   FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('bill_id', NULL, 'deleted_lines', 0, 'already_deleted', false,
                              'not_found', true, 'stock', '[]'::jsonb);
  END IF;

  IF v_first.deleted_at IS NOT NULL THEN
    RETURN jsonb_build_object('bill_id', COALESCE(v_first.bill_id, v_first.id), 'deleted_lines', 0,
                              'already_deleted', true, 'not_found', false, 'stock', '[]'::jsonb);
  END IF;

  -- Old bill-grain posting anywhere in this bill: post_purchase_to_ledger's test.
  IF v_first.bill_id IS NOT NULL THEN
    v_legacy := EXISTS (
      SELECT 1
        FROM public.account_transactions at
        JOIN public.purchases sib ON sib.id = at.ref_id
       WHERE at.ref_type = 'PURCHASE'
         AND at.tenant_id = p_tenant_id
         AND sib.bill_id  = v_first.bill_id
         AND abs(at.amount - COALESCE(sib.total_amount, 0)) > 0.01
         AND abs(at.amount - public.purchase_paid_at_counter(sib.tenant_id, sib.id, sib.total_amount,
                                                             sib.paid_amount, sib.payment_type)) > 0.01);
  END IF;

  IF p_whole_bill AND v_first.bill_id IS NOT NULL THEN
    PERFORM 1 FROM public.purchases
     WHERE tenant_id = p_tenant_id AND bill_id = v_first.bill_id AND deleted_at IS NULL
     FOR UPDATE;
    SELECT array_agg(id ORDER BY created_at, id) INTO v_ids
      FROM public.purchases
     WHERE tenant_id = p_tenant_id AND bill_id = v_first.bill_id AND deleted_at IS NULL;
  ELSE
    v_ids := ARRAY[v_first.id];
    IF v_legacy AND EXISTS (SELECT 1 FROM public.purchases
                             WHERE tenant_id = p_tenant_id AND bill_id = v_first.bill_id
                               AND deleted_at IS NULL AND id <> v_first.id) THEN
      RAISE EXCEPTION USING
        MESSAGE = 'This bill was saved the older way, with one cash entry for the whole bill. Delete the whole bill instead of one line.',
        HINT    = 'PURCHASE_DELETE_WHOLE_BILL';
    END IF;
  END IF;

  -- ── refusals: nothing is written until every check has passed ──────────
  IF EXISTS (SELECT 1 FROM public.purchase_returns
              WHERE tenant_id = p_tenant_id AND purchase_id = ANY (v_ids) AND deleted_at IS NULL) THEN
    RAISE EXCEPTION USING
      MESSAGE = 'Goods from this bill were returned to the supplier, so it cannot be deleted. A purchase return cannot be undone yet.',
      HINT    = 'PURCHASE_HAS_RETURN';
  END IF;

  SELECT count(*), COALESCE(sum(amount), 0) INTO v_n, v_sum
    FROM public.supplier_payments sp
   WHERE sp.tenant_id = p_tenant_id AND sp.deleted_at IS NULL
     AND sp.purchase_id = ANY (v_ids);
  IF v_n > 0 THEN
    RAISE EXCEPTION USING
      MESSAGE = format('%s %s of %s to the supplier %s recorded against this bill. Delete %s first (Supplier, Payments), then delete the bill.',
                       v_n, CASE WHEN v_n = 1 THEN 'payment' ELSE 'payments' END,
                       to_char(v_sum, 'FM999,999,999,990.00'),
                       CASE WHEN v_n = 1 THEN 'is' ELSE 'are' END,
                       CASE WHEN v_n = 1 THEN 'it' ELSE 'them' END),
      HINT    = 'PURCHASE_HAS_PAYMENTS';
  END IF;

  FOR v_line IN SELECT * FROM public.purchases WHERE tenant_id = p_tenant_id AND id = ANY (v_ids) LOOP
    v_name := COALESCE((SELECT name FROM public.products
                         WHERE id = v_line.linked_product_id AND tenant_id = p_tenant_id), 'A product');
    FOR v_batch IN SELECT * FROM public.product_batches
                    WHERE tenant_id = p_tenant_id AND purchase_id = v_line.id AND deleted_at IS NULL LOOP
      IF v_batch.qty_remaining < v_batch.qty_received
         OR EXISTS (SELECT 1 FROM public.sale_batch_consumption WHERE batch_id = v_batch.id) THEN
        RAISE EXCEPTION USING
          MESSAGE = format('%s: %s of the %s on this bill are already sold or used, so the bill cannot be deleted. Record a purchase return for what is left instead.',
                           v_name, trim(to_char(v_batch.qty_received - v_batch.qty_remaining, 'FM999999990.###')),
                           trim(to_char(v_batch.qty_received, 'FM999999990.###'))),
          HINT    = 'PURCHASE_GOODS_USED';
      END IF;
    END LOOP;

    IF v_line.linked_product_id IS NOT NULL AND COALESCE(v_line.quantity, 0) > 0 THEN
      v_loc := NULL;
      SELECT warehouse_id INTO v_loc FROM public.product_batches
       WHERE tenant_id = p_tenant_id AND purchase_id = v_line.id AND warehouse_id IS NOT NULL LIMIT 1;
      IF v_loc IS NULL THEN
        SELECT id INTO v_loc FROM public.inventory_locations
         WHERE tenant_id = p_tenant_id AND type = 'WAREHOUSE' LIMIT 1;
      END IF;
      IF v_loc IS NOT NULL THEN
        SELECT COALESCE(sum(quantity), 0) INTO v_have FROM public.inventory_balances
         WHERE tenant_id = p_tenant_id AND product_id = v_line.linked_product_id AND location_id = v_loc;
        IF v_have < v_line.quantity THEN
          RAISE EXCEPTION USING
            MESSAGE = format('%s: only %s left in stock, and this bill added %s. The rest was sold or moved, so the bill cannot be deleted.',
                             v_name, trim(to_char(v_have, 'FM999999990.###')), trim(to_char(v_line.quantity, 'FM999999990.###'))),
            HINT    = 'PURCHASE_STOCK_SHORT';
        END IF;
      END IF;
    END IF;
  END LOOP;

  -- ── writes ─────────────────────────────────────────────────────────────
  FOR v_line IN SELECT * FROM public.purchases WHERE tenant_id = p_tenant_id AND id = ANY (v_ids) ORDER BY created_at, id LOOP
    v_loc := NULL;
    IF v_line.linked_product_id IS NOT NULL AND COALESCE(v_line.quantity, 0) > 0 THEN
      SELECT warehouse_id INTO v_loc FROM public.product_batches
       WHERE tenant_id = p_tenant_id AND purchase_id = v_line.id AND warehouse_id IS NOT NULL LIMIT 1;
      IF v_loc IS NULL THEN
        SELECT id INTO v_loc FROM public.inventory_locations
         WHERE tenant_id = p_tenant_id AND type = 'WAREHOUSE' LIMIT 1;
      END IF;
      IF v_loc IS NOT NULL THEN
        PERFORM public.adjust_inventory_atomic(
          v_line.linked_product_id, v_loc, -v_line.quantity,
          'Purchase deleted: ' || v_line.id, COALESCE(v_user, 'system'), p_tenant_id,
          NULL, v_line.id, 'PURCHASE', false, NULL, NULL);
        v_stock := v_stock || jsonb_build_object('product_id', v_line.linked_product_id,
                                                 'quantity', v_line.quantity, 'location_id', v_loc);
      END IF;
    END IF;

    UPDATE public.product_batches
       SET qty_remaining = 0, deleted_at = now(), updated_at = now()
     WHERE tenant_id = p_tenant_id AND purchase_id = v_line.id AND deleted_at IS NULL;
    IF v_line.linked_product_id IS NOT NULL THEN
      PERFORM public.recompute_product_cost(p_tenant_id, v_line.linked_product_id);
    END IF;

    -- What process_purchase added to the supplier: total - paid (its CASE).
    v_added := COALESCE(v_line.total_amount, 0)
               - CASE WHEN v_line.paid_amount IS NOT NULL
                        THEN GREATEST(0, LEAST(v_line.paid_amount, COALESCE(v_line.total_amount, 0)))
                      WHEN UPPER(COALESCE(v_line.payment_type, '')) IN ('CREDIT', 'UDHAAR', 'POST-CAPITAL') THEN 0
                      ELSE COALESCE(v_line.total_amount, 0) END;
    IF v_added > 0 AND v_line.supplier_id IS NOT NULL THEN
      UPDATE public.suppliers
         SET balance = COALESCE(balance, 0) - v_added
       WHERE id = v_line.supplier_id AND tenant_id = p_tenant_id;
    END IF;

    -- Its own triggers: cash OUT (per-line posting) and GL journal.
    UPDATE public.purchases SET deleted_at = now(), updated_at = now()
     WHERE id = v_line.id AND tenant_id = p_tenant_id;

    -- Edit deltas written before 20270112 belong to this line.
    DELETE FROM public.account_transactions
     WHERE tenant_id = p_tenant_id AND ref_type = 'PURCHASE_EDIT' AND ref_id = v_line.id;
  END LOOP;

  -- Old bill-grain cash rows of a bill now wholly deleted (the trigger leaves them).
  IF v_legacy AND NOT EXISTS (SELECT 1 FROM public.purchases
                               WHERE tenant_id = p_tenant_id AND deleted_at IS NULL
                                 AND bill_id = v_first.bill_id) THEN
    DELETE FROM public.account_transactions at
     USING public.purchases sib
     WHERE at.tenant_id = p_tenant_id AND at.ref_type IN ('PURCHASE', 'PURCHASE_EDIT')
       AND sib.id = at.ref_id AND sib.tenant_id = p_tenant_id AND sib.bill_id = v_first.bill_id;
  END IF;

  RETURN jsonb_build_object('bill_id', COALESCE(v_first.bill_id, v_first.id),
                            'deleted_lines', array_length(v_ids, 1),
                            'already_deleted', false, 'not_found', false, 'stock', v_stock);
END;
$function$
