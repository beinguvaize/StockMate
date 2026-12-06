-- delete_purchase: deleting a purchase bill takes its stock and money back
-- ============================================================================
--
-- Reworked 6 Dec 2026 (was 20270105_d_delete_purchase). Re-derived for the
-- purchase model production actually has (read 6 Dec 2026). The old version
-- assumed DEV-only work that is NOT on production and is dropped here:
-- purchases.amount_owed, <line>-PAY / <line>-REST payment rows,
-- purchase_cash_at_bill() and purchase_ledger_bill_grain().
--
-- Production today:
--   * process_purchase inserts the line with paid_amount =
--       p_paid_amount clamped to [0, total]  if sent,
--       0                                    for CREDIT / UDHAAR / POST-CAPITAL,
--       total                                otherwise,
--     adds a batch (no warehouse_id) and recompute_product_cost, adds the
--     stock at p_location_id, else the first WAREHOUSE (LIMIT 1), through
--     adjust_inventory_atomic, and adds total - paid_amount to
--     suppliers.balance (any payment type).
--   * Later payments: settle_purchase_payment raises paid_amount and inserts a
--     supplier_payments row with purchase_id, lowering suppliers.balance.
--   * Cash book: post_purchase_to_ledger posts purchase_paid_at_counter as one
--     PURCHASE OUT per line, and on deleted_at withdraws it -- except on a
--     bill still on the old bill-grain posting (one row for the bill), which
--     it leaves alone. GL: gl_post_purchases drops the line's journal on
--     deleted_at.
--   * Nothing deletes a purchase on the server. The web wrote
--     purchases.deleted_at from the browser: stock stayed, the batch stayed
--     open (costPrice kept averaging goods the shop never had), the supplier
--     kept what the bill added.
--
-- After: delete_purchase(p_tenant_id, p_purchase_id, p_whole_bill DEFAULT true)
-- returns jsonb { bill_id, deleted_lines, already_deleted, not_found, stock }.
--   1. tenant guard; permission caller_may('purchases','edit') for a signed-in
--      caller                                              BILL_DELETE_NOT_ALLOWED
--   2. the line (row locked).
--      * unknown id: { not_found: true, deleted_lines: 0 }, nothing written.
--        This is also the answer to the phone's '__phone_probe__' call.
--      * already deleted: { already_deleted: true }, nothing written (a resend
--        after a committed delete is a no-op).
--   3. the lines: every live line with the same bill_id unless p_whole_bill is
--      false; a line with no bill_id is its own bill. One line of a bill still
--      on the old bill-grain posting is refused (the cash row belongs to the
--      bill); the test is post_purchase_to_ledger's own EXISTS
--                                                          PURCHASE_DELETE_WHOLE_BILL
--   4. refusals, all checked before anything is written:
--      * a live purchase return against a line             PURCHASE_HAS_RETURN
--      * a live supplier payment against a line            PURCHASE_HAS_PAYMENTS
--        (delete_supplier_payment reverses it exactly; then the bill can go)
--      * goods from a line already sold or used: its batch has consumption
--        rows or less remaining than received              PURCHASE_GOODS_USED
--      * less stock at the store than the line added       PURCHASE_STOCK_SHORT
--        (adjust_inventory_atomic would quietly stop at 0)
--   5. per line:
--      * stock out of the store it went into: the batch's warehouse_id, else
--        the expression process_purchase uses (first WAREHOUSE, LIMIT 1).
--        process_purchase does not record p_location_id; a line bought into
--        another store meets PURCHASE_STOCK_SHORT if the first warehouse does
--        not hold it, instead of taking stock from the wrong place silently.
--        adjust_inventory_atomic (12 args), p_consume_batches false, movement
--        'Purchase deleted: <id>';
--      * its batch closed (qty_remaining 0, deleted_at) and
--        recompute_product_cost run. Cost rule (frozen) untouched: costPrice is
--        changed only by recompute_product_cost, its only writer; no sale is
--        re-costed (a sold batch is refused in step 4);
--      * suppliers.balance minus what the line added: total -
--        clamp(paid_amount), process_purchase's CASE on the stored values,
--        never below 0. Payments against it are refused in step 4, so nothing
--        else moved it;
--      * deleted_at; the line's triggers withdraw its PURCHASE OUT and its GL
--        journal (post_purchase_to_ledger, gl_post_purchases);
--      * any old PURCHASE_EDIT cash rows of the line (written before 20270112)
--        are removed: they belong to a line that no longer exists.
--   6. a bill on the old bill-grain posting, now wholly deleted: its PURCHASE
--      cash rows are removed (the trigger leaves them, see above). Deleting an
--      account_transactions row writes its tombstone (sync_record_delete).
--
-- Known edge (not new, listed in the PR): a part-paid CASH line edited to a
-- new total has its supplier balance left as it was by reconcile_purchase_money;
-- delete takes back total - paid at the current figures.
--
-- New function, no overload, no trigger. SECURITY DEFINER, pinned search_path.
-- EXECUTE: authenticated, service_role.
--
-- Rollback: DROP FUNCTION public.delete_purchase(uuid, text, boolean);
-- (purchases deleted meanwhile stay deleted, their stock and money reversed.)

DO $guard$
DECLARE
  r record;
  v text;
BEGIN
  IF to_regprocedure('public.caller_may(text,text)') IS NULL THEN
    RAISE EXCEPTION 'caller_may is missing: apply 20270133_caller_may first.';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_proc WHERE proname = 'delete_purchase' AND pronamespace = 'public'::regnamespace) THEN
    RAISE EXCEPTION 'delete_purchase already exists: this migration has run, or something else defined it';
  END IF;
  -- The bodies this function calls or mirrors, as read on production 6 Dec 2026.
  FOR r IN SELECT * FROM (VALUES
    ('public.adjust_inventory_atomic(text,uuid,numeric,text,text,uuid,text,text,text,boolean,numeric,text)', '3930c53dda1f1718301d4958346a9fd1'),
    ('public.recompute_product_cost(uuid,text)', '53abaabb5019d66ba24ef528b704c147'),
    ('public.post_purchase_to_ledger()', '5ef6d2647d26bc738b6116fd6806ea15'),
    ('public.gl_post_purchases()', 'a06d01c580d58ca24a5a26ceb9a2006f'),
    ('public.purchase_paid_at_counter(uuid,text,numeric,numeric,text)', '8c57b40b21edd8fdc9c13273769ee7e5'),
    ('public.process_purchase(text,text,numeric,numeric,text,text,text,text,text,uuid,uuid,text,numeric,numeric,numeric,numeric,numeric,numeric,boolean,text,text)', '7dea85a342cf8fb7db327bda28499176')
  ) t(sig, m) LOOP
    v := CASE WHEN to_regprocedure(r.sig) IS NULL THEN 'MISSING'
              ELSE md5(pg_get_functiondef(r.sig::regprocedure)) END;
    IF v <> r.m THEN
      RAISE EXCEPTION '% is not the body this migration was written against (md5 %). Aborting.', r.sig, v;
    END IF;
  END LOOP;
  IF (SELECT count(*) FROM pg_proc WHERE proname = 'adjust_inventory_atomic' AND pronamespace = 'public'::regnamespace) <> 1 THEN
    RAISE EXCEPTION 'adjust_inventory_atomic has more than one signature: resolve that first';
  END IF;
END
$guard$;

CREATE FUNCTION public.delete_purchase(p_tenant_id uuid, p_purchase_id text, p_whole_bill boolean DEFAULT true)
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
  IF p_tenant_id IS DISTINCT FROM public.current_tenant_id() AND NOT public.is_global_admin() THEN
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
$function$;

REVOKE ALL ON FUNCTION public.delete_purchase(uuid, text, boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.delete_purchase(uuid, text, boolean) TO authenticated, service_role;

COMMENT ON FUNCTION public.delete_purchase(uuid, text, boolean) IS
  'Deletes a purchase line or its whole bill: stock out, batch closed, cost recomputed, supplier balance reversed; refuses returns, payments, used goods, short stock. Unknown id answers {not_found:true}.';

NOTIFY pgrst, 'reload schema';
