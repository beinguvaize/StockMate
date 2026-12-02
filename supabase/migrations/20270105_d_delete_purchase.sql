-- delete_purchase: deleting a purchase bill takes its stock and money back
-- ============================================================================
--
-- Before: there was no server delete for a purchase. The web wrote
-- purchases.deleted_at from the browser ("This will NOT reverse inventory").
-- The purchase's own triggers then withdrew its cash OUT, its own
-- <line>-PAY / <line>-REST payment rows (their OUT and journal) and its GL
-- journal -- but:
--   * the stock it added stayed in inventory_balances and its batch stayed
--     open (costPrice kept averaging a batch the shop never had);
--   * suppliers.balance kept what the credit bill added;
--   * a bill with later payments, credit notes or a purchase return against
--     it was deleted all the same, leaving those payments pointing at a
--     deleted bill and the balance off by them.
--
-- After: delete_purchase(p_tenant_id, p_purchase_id, p_whole_bill DEFAULT true)
-- returns jsonb { bill_id, deleted_lines, already_deleted, stock: [...] }.
--   1. tenant guard; permission caller_may('purchases','edit')  BILL_DELETE_NOT_ALLOWED
--   2. the line (row locked). Already deleted: { already_deleted: true },
--      nothing written (a retry after a committed delete is a no-op).
--   3. the lines: the whole bill (every live line with its bill_id) unless
--      p_whole_bill is false; a line with no bill_id is its own bill.
--      A single line of a bill still on the old bill-grain ledger is refused
--      (its cash OUT belongs to the bill)                   PURCHASE_DELETE_WHOLE_BILL
--   4. refusals, all checked before anything is written:
--      * a live purchase return against any line          PURCHASE_HAS_RETURN
--        (no server function undoes a purchase return yet)
--      * any live supplier payment or credit-note offset against a line other
--        than the bill's own <line>-PAY / <line>-REST     PURCHASE_HAS_PAYMENTS
--        ("delete those payments first": delete_supplier_payment reverses
--        them exactly, then the bill can go)
--      * goods from the bill already sold or used (its batch has consumption
--        rows, or less remaining than received)            PURCHASE_GOODS_USED
--        (COGS is frozen: a sold batch is never rewritten here)
--      * less in stock at the store than the bill added   PURCHASE_STOCK_SHORT
--        (adjust_inventory_atomic would quietly stop at 0)
--   5. per line: stock out of the store it went into (the batch's warehouse,
--      else the same first-warehouse rule process_purchase used) through
--      adjust_inventory_atomic (movement log 'Purchase deleted: <id>'); its
--      batch closed (qty_remaining 0, deleted_at) and recompute_product_cost
--      run (the only writer of costPrice); a credit line takes back from
--      suppliers.balance exactly what it still added (amount owed - paid);
--      then deleted_at, whose triggers withdraw the line's own cash OUT, its
--      own -PAY / -REST rows (their OUT and journal) and its GL journal.
--   6. the bill's leftover PURCHASE / PURCHASE_EDIT cash rows (old bill-grain
--      ledger) are removed once every line is gone.
--
-- Needs DEV's purchase money work (amount_owed, paid_account_id, -PAY rows,
-- purchase_cash_at_bill, purchase_ledger_bill_grain): asserted below.
--
-- New function, no overload, no trigger. VOLATILE, SECURITY DEFINER.
-- EXECUTE: authenticated, service_role.
--
-- Rollback: DROP FUNCTION public.delete_purchase(uuid, text, boolean);
-- (purchases deleted meanwhile stay deleted, their stock and money reversed.)

DO $guard$
BEGIN
  IF to_regprocedure('public.caller_may(text,text)') IS NULL THEN
    RAISE EXCEPTION 'caller_may is missing: apply 20270105_a_caller_may first.';
  END IF;
  IF to_regprocedure('public.purchase_ledger_bill_grain(uuid,text)') IS NULL
     OR to_regprocedure('public.purchase_cash_at_bill(uuid,text,numeric)') IS NULL
     OR to_regprocedure('public.gl_is_credit_purchase(text)') IS NULL
     OR to_regprocedure('public.adjust_inventory_atomic(text,uuid,numeric,text,text,uuid,text,text,text,boolean,numeric)') IS NULL
     OR to_regprocedure('public.recompute_product_cost(uuid,text)') IS NULL
     OR NOT EXISTS (SELECT 1 FROM information_schema.columns
                     WHERE table_schema = 'public' AND table_name = 'purchases' AND column_name = 'amount_owed')
     OR NOT EXISTS (SELECT 1 FROM information_schema.columns
                     WHERE table_schema = 'public' AND table_name = 'product_batches' AND column_name = 'deleted_at') THEN
    RAISE EXCEPTION 'delete_purchase needs the purchase money migrations (amount_owed, -PAY rows, purchase_cash_at_bill) applied first.';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_proc WHERE proname = 'delete_purchase' AND pronamespace = 'public'::regnamespace
               AND position('delete_purchase (20270105_d)' IN prosrc) = 0) THEN
    RAISE EXCEPTION 'A different delete_purchase already exists. Aborting.';
  END IF;
END
$guard$;

CREATE OR REPLACE FUNCTION public.delete_purchase(p_tenant_id uuid, p_purchase_id text, p_whole_bill boolean DEFAULT true)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
-- delete_purchase (20270105_d)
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
  v_stock   jsonb := '[]'::jsonb;
  v_user    text := (auth.uid())::text;
BEGIN
  IF p_tenant_id IS DISTINCT FROM public.current_tenant_id() AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Access denied';
  END IF;

  IF NOT public.caller_may('purchases', 'edit') THEN
    RAISE EXCEPTION USING
      MESSAGE = 'You do not have permission to delete purchases. Ask the shop owner to give you Purchases edit rights.',
      HINT    = 'BILL_DELETE_NOT_ALLOWED';
  END IF;

  SELECT * INTO v_first FROM public.purchases
   WHERE id = p_purchase_id AND tenant_id = p_tenant_id
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Purchase % not found for tenant %', p_purchase_id, p_tenant_id;
  END IF;

  IF v_first.deleted_at IS NOT NULL THEN
    RETURN jsonb_build_object('bill_id', COALESCE(v_first.bill_id, v_first.id),
                              'deleted_lines', 0, 'already_deleted', true, 'stock', '[]'::jsonb);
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
    IF v_first.bill_id IS NOT NULL
       AND EXISTS (SELECT 1 FROM public.purchases
                    WHERE tenant_id = p_tenant_id AND bill_id = v_first.bill_id
                      AND deleted_at IS NULL AND id <> v_first.id)
       AND public.purchase_ledger_bill_grain(p_tenant_id, v_first.id) THEN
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
     AND sp.purchase_id = ANY (v_ids)
     AND sp.id <> sp.purchase_id || '-PAY'
     AND sp.id NOT LIKE sp.purchase_id || '-REST%';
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
    v_name := COALESCE((SELECT name FROM public.products WHERE id = v_line.linked_product_id), 'A product');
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
          'Purchase deleted: ' || v_line.id, COALESCE(v_user, 'system'), p_tenant_id);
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

    -- What this credit line still adds to the supplier's balance.
    IF public.gl_is_credit_purchase(v_line.payment_type) AND v_line.supplier_id IS NOT NULL THEN
      UPDATE public.suppliers
         SET balance = COALESCE(balance, 0)
                       - GREATEST(0, COALESCE(v_line.amount_owed, v_line.total_amount, 0) - COALESCE(v_line.paid_amount, 0))
       WHERE id = v_line.supplier_id AND tenant_id = p_tenant_id;
    END IF;

    -- Its own triggers: cash OUT, own -PAY / -REST rows, GL journal.
    UPDATE public.purchases SET deleted_at = now(), updated_at = now()
     WHERE id = v_line.id AND tenant_id = p_tenant_id;
  END LOOP;

  -- Old bill-grain cash rows of a bill now wholly deleted.
  IF NOT EXISTS (SELECT 1 FROM public.purchases
                  WHERE tenant_id = p_tenant_id AND deleted_at IS NULL
                    AND bill_id IS NOT DISTINCT FROM v_first.bill_id
                    AND (v_first.bill_id IS NOT NULL OR id = v_first.id)) THEN
    DELETE FROM public.account_transactions
     WHERE tenant_id = p_tenant_id AND ref_type IN ('PURCHASE', 'PURCHASE_EDIT')
       AND ref_id = ANY (v_ids);
  END IF;

  RETURN jsonb_build_object('bill_id', COALESCE(v_first.bill_id, v_first.id),
                            'deleted_lines', array_length(v_ids, 1),
                            'already_deleted', false, 'stock', v_stock);
END;
$function$;

REVOKE ALL ON FUNCTION public.delete_purchase(uuid, text, boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.delete_purchase(uuid, text, boolean) TO authenticated, service_role;
