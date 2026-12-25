-- Production's bodies of the purchase edit, purchase delete, batch write-off and bulk add functions
-- (read 24 Dec 2026), for same_document_waits_local.sh, which checks the md5 of those 20270274
-- changes. Never apply this file to a shared database.

CREATE OR REPLACE FUNCTION public.resync_purchase_batch(p_purchase_id text, p_tenant_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_tenant     uuid;
  v_qty        numeric;
  v_date       date;
  v_supplier   text;
  v_product    text;
  v_batch_id   uuid;
  v_batches    int;
  v_old_prod   text;
  v_received   numeric;
  v_remaining  numeric;
  v_consumed   numeric;
  v_loc        uuid;
  v_sold       int;
BEGIN
  IF NOT (is_global_admin() OR COALESCE(p_tenant_id = current_tenant_id(), false)) THEN
    RAISE EXCEPTION 'Not authorised for tenant %', p_tenant_id;
  END IF;

  SELECT tenant_id, quantity, date::date, supplier_id, linked_product_id
    INTO v_tenant, v_qty, v_date, v_supplier, v_product
  FROM public.purchases
  WHERE id = p_purchase_id AND tenant_id = p_tenant_id AND deleted_at IS NULL;

  IF v_tenant IS NULL THEN
    RAISE EXCEPTION 'Purchase % not found for tenant %', p_purchase_id, p_tenant_id;
  END IF;

  SELECT count(*) INTO v_batches
  FROM public.product_batches
  WHERE purchase_id = p_purchase_id AND tenant_id = p_tenant_id;

  IF v_batches = 0 THEN
    RETURN;
  ELSIF v_batches > 1 THEN
    RAISE EXCEPTION 'Purchase % has % batches; resync needs exactly one',
      p_purchase_id, v_batches;
  END IF;

  SELECT id, product_id, qty_received, qty_remaining, warehouse_id
    INTO v_batch_id, v_old_prod, v_received, v_remaining, v_loc
  FROM public.product_batches
  WHERE purchase_id = p_purchase_id AND tenant_id = p_tenant_id
  FOR UPDATE;

  v_consumed := v_received - v_remaining;

  IF v_old_prod IS DISTINCT FROM v_product THEN

    SELECT count(*) INTO v_sold
    FROM public.sale_batch_consumption WHERE batch_id = v_batch_id;

    IF v_sold > 0 OR v_consumed <> 0 THEN
      RAISE EXCEPTION
        'Cannot move batch for % to a different product: % units already sold from it (% consumption rows). Correct the sales first.',
        p_purchase_id, v_consumed, v_sold;
    END IF;

    IF v_loc IS NULL THEN
      SELECT id INTO v_loc FROM public.inventory_locations
      WHERE tenant_id = p_tenant_id AND type = 'WAREHOUSE' LIMIT 1;
    END IF;

    IF v_loc IS NULL THEN
      RAISE EXCEPTION 'No warehouse location for tenant %; cannot move stock', p_tenant_id;
    END IF;

    UPDATE public.product_batches SET product_id = v_product WHERE id = v_batch_id;

    UPDATE public.inventory_balances
       SET quantity = quantity - v_remaining
     WHERE product_id = v_old_prod AND location_id = v_loc;

    INSERT INTO public.inventory_balances (id, tenant_id, product_id, location_id, quantity)
    VALUES (gen_random_uuid(), p_tenant_id, v_product, v_loc, v_remaining)
    ON CONFLICT (product_id, location_id)
    DO UPDATE SET quantity = public.inventory_balances.quantity + EXCLUDED.quantity;

    INSERT INTO public.movement_log (id, date, product_id, product_name, type, quantity, reason, tenant_id, batch_id)
    SELECT gen_random_uuid()::text, CURRENT_DATE, v_old_prod,
           (SELECT name FROM public.products WHERE id = v_old_prod),
           'OUT', v_remaining,
           'Purchase ' || p_purchase_id || ' re-linked: batch moved out',
           p_tenant_id, v_batch_id
    UNION ALL
    SELECT gen_random_uuid()::text, CURRENT_DATE, v_product,
           (SELECT name FROM public.products WHERE id = v_product),
           'IN', v_remaining,
           'Purchase ' || p_purchase_id || ' re-linked: batch moved in',
           p_tenant_id, v_batch_id;

    PERFORM public.recompute_product_cost(p_tenant_id, v_old_prod);
  END IF;

  IF v_qty IS NULL OR v_qty <= 0 THEN
    RAISE EXCEPTION 'Purchase % has quantity %; a batch must hold more than zero',
      p_purchase_id, v_qty;
  END IF;

  IF v_qty < v_consumed THEN
    RAISE EXCEPTION
      'Cannot resize batch for % to %: % units have already been consumed from it',
      p_purchase_id, v_qty, v_consumed;
  END IF;

  UPDATE public.product_batches
     SET qty_received  = v_qty,
         qty_remaining = v_qty - v_consumed,
         received_date = COALESCE(v_date, received_date),
         supplier_id   = v_supplier
   WHERE id = v_batch_id;

  PERFORM public.recompute_product_cost(p_tenant_id, v_product);
END;
$function$;

CREATE OR REPLACE FUNCTION public.edit_purchase(p_purchase_id text, p_tenant_id uuid, p_product_id text, p_supplier_id text, p_quantity numeric, p_total_amount numeric, p_unit_cost numeric, p_payment_type text, p_date text, p_notes text, p_user_id text, p_account_id text DEFAULT NULL::text, p_taxable_amount numeric DEFAULT NULL::numeric, p_tax_rate numeric DEFAULT NULL::numeric, p_cgst_amount numeric DEFAULT NULL::numeric, p_sgst_amount numeric DEFAULT NULL::numeric, p_igst_amount numeric DEFAULT NULL::numeric, p_itc_eligible boolean DEFAULT NULL::boolean, p_supplier_gstin text DEFAULT NULL::text, p_place_of_supply text DEFAULT NULL::text, p_round_off numeric DEFAULT NULL::numeric, p_prices_include_gst boolean DEFAULT NULL::boolean)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_old_total    numeric;
  v_old_type     text;
  v_old_supplier text;
  v_old_qty      numeric;
  v_old_product  text;
  v_old_date     date;
  v_supplier_nm  text;
  v_qty_delta    numeric;
  v_loc          uuid;
  v_t            record;
  v_old_round    numeric;
  v_old_basis    boolean;
  v_round        numeric;
  v_after        public.purchases;
  v_cost         numeric;
BEGIN
  IF NOT (is_global_admin() OR COALESCE(p_tenant_id = current_tenant_id(), false)) THEN
    RAISE EXCEPTION 'Not authorised for tenant %', p_tenant_id;
  END IF;

  SELECT total_amount, payment_type, supplier_id, quantity, linked_product_id, date::date,
         round_off, prices_include_gst
    INTO v_old_total, v_old_type, v_old_supplier, v_old_qty, v_old_product, v_old_date,
         v_old_round, v_old_basis
  FROM public.purchases
  WHERE id = p_purchase_id AND tenant_id = p_tenant_id AND deleted_at IS NULL
  FOR UPDATE;

  IF v_old_total IS NULL THEN
    RAISE EXCEPTION 'Purchase % not found for tenant %', p_purchase_id, p_tenant_id;
  END IF;

  v_qty_delta := COALESCE(p_quantity,0) - COALESCE(v_old_qty,0);

  SELECT name INTO v_supplier_nm
  FROM public.suppliers WHERE id = p_supplier_id AND tenant_id = p_tenant_id;

  -- purchase_bill_total_with_gst (20270163). Round-off: NULL keeps what the
  -- line was saved with.
  IF p_round_off IS NOT NULL AND abs(p_round_off) > 1.00 THEN
    RAISE EXCEPTION 'PURCHASE_ROUND_OFF_TOO_BIG: a bill''s round-off can be at most 1.00 either way (got %)', p_round_off;
  END IF;
  v_round := COALESCE(p_round_off, v_old_round, 0);
  -- A line saved by an app that asked "Prices on the bill are" is re-taxed
  -- only by one that asks too: an older app would read its with-GST total
  -- as a price before GST and add the GST again.
  IF v_old_basis IS NOT NULL AND p_prices_include_gst IS NULL
     AND (p_tax_rate IS NOT NULL OR p_taxable_amount IS NOT NULL) THEN
    RAISE EXCEPTION 'PURCHASE_EDIT_NEEDS_UPDATE: this bill was saved with its GST worked out by a newer app; update the app to edit it';
  END IF;

  -- Tax sent: checked and saved. None sent: the saved tax stays as it is.
  SELECT * INTO v_t FROM public.purchase_line_tax_verdict(
    p_tenant_id, p_supplier_id, p_total_amount - v_round, p_taxable_amount, p_tax_rate,
    p_cgst_amount, p_sgst_amount, p_igst_amount, p_itc_eligible, p_supplier_gstin);

  IF v_t.has_tax AND p_prices_include_gst IS NOT NULL
     AND abs(COALESCE(p_total_amount, 0) - v_round - (round(p_taxable_amount, 2)
             + COALESCE(p_cgst_amount, 0) + COALESCE(p_sgst_amount, 0) + COALESCE(p_igst_amount, 0))) > 0.05 THEN
    RAISE EXCEPTION 'PURCHASE_TOTAL_MISMATCH: line total % is not its taxable value % plus GST', p_total_amount, p_taxable_amount;
  END IF;

  UPDATE public.purchases
     SET linked_product_id = p_product_id,
         supplier_id       = p_supplier_id,
         supplier_name     = COALESCE(v_supplier_nm, supplier_name),
         quantity          = p_quantity,
         total_amount      = p_total_amount,
         payment_type      = p_payment_type,
         date              = p_date,
         notes             = p_notes,
         round_off         = CASE WHEN p_round_off IS NULL THEN round_off ELSE NULLIF(round(p_round_off, 2), 0) END,
         prices_include_gst = COALESCE(p_prices_include_gst, prices_include_gst),
         taxable_amount    = CASE WHEN v_t.has_tax THEN round(p_taxable_amount, 2) ELSE taxable_amount END,
         tax_rate          = CASE WHEN v_t.has_tax THEN p_tax_rate ELSE tax_rate END,
         cgst_amount       = CASE WHEN v_t.has_tax THEN round(COALESCE(p_cgst_amount, 0), 2) ELSE cgst_amount END,
         sgst_amount       = CASE WHEN v_t.has_tax THEN round(COALESCE(p_sgst_amount, 0), 2) ELSE sgst_amount END,
         igst_amount       = CASE WHEN v_t.has_tax THEN round(COALESCE(p_igst_amount, 0), 2) ELSE igst_amount END,
         itc_eligible      = CASE WHEN v_t.has_tax THEN v_t.itc_eligible ELSE itc_eligible END,
         supplier_gstin    = CASE WHEN v_t.has_tax THEN v_t.supplier_gstin ELSE supplier_gstin END,
         place_of_supply   = CASE WHEN v_t.has_tax THEN COALESCE(NULLIF(trim(p_place_of_supply), ''), place_of_supply) ELSE place_of_supply END
   WHERE id = p_purchase_id AND tenant_id = p_tenant_id;

  -- Stock cost (20270163). A line saved with "Prices on the bill are" is
  -- costed here from what was just saved, by the rule a new purchase uses
  -- (purchase_line_stock_amount), to 4 places, whatever the app sent. A
  -- line without it (older apps) keeps the rule it had: the per-unit cost
  -- the app sends.
  SELECT * INTO v_after
    FROM public.purchases WHERE id = p_purchase_id AND tenant_id = p_tenant_id;
  IF COALESCE(p_quantity, 0) > 0 AND v_after.prices_include_gst IS NOT NULL THEN
    v_cost := ROUND(public.purchase_line_stock_amount(v_after) / p_quantity, 4);
    IF EXISTS (SELECT 1 FROM public.product_batches
                WHERE purchase_id = p_purchase_id AND tenant_id = p_tenant_id
                  AND unit_cost IS DISTINCT FROM v_cost) THEN
      PERFORM public.recost_purchase_batches(p_purchase_id, v_cost, p_tenant_id);
    END IF;
  ELSIF COALESCE(p_unit_cost,0) > 0 THEN
    PERFORM public.recost_purchase_batches(p_purchase_id, p_unit_cost, p_tenant_id);
  END IF;

  IF p_product_id IS DISTINCT FROM v_old_product
     OR v_qty_delta <> 0
     OR p_date::date IS DISTINCT FROM v_old_date
     OR p_supplier_id IS DISTINCT FROM v_old_supplier THEN
    PERFORM public.resync_purchase_batch(p_purchase_id, p_tenant_id);
  END IF;

  IF v_qty_delta <> 0 AND p_product_id IS NOT NULL THEN
    SELECT id INTO v_loc FROM public.inventory_locations
    WHERE tenant_id = p_tenant_id AND type = 'WAREHOUSE' LIMIT 1;

    IF v_loc IS NOT NULL THEN
      PERFORM public.adjust_inventory_atomic(
        p_product_id, v_loc, v_qty_delta,
        'Purchase edit: ' || p_purchase_id, p_user_id, p_tenant_id);
    END IF;
  END IF;

  PERFORM public.reconcile_purchase_money(
    p_purchase_id, p_tenant_id, v_old_total, v_old_type, v_old_supplier, p_account_id);
END;
$function$;

CREATE OR REPLACE FUNCTION public.edit_purchase_bill(p_tenant_id uuid, p_bill_id text, p_supplier_id text, p_payment_type text, p_date text, p_bill_no text, p_lines jsonb, p_user_id text DEFAULT NULL::text, p_account_id text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_line   jsonb;
  v_ids    text[];
  v_known  text[];
  v_count  integer := 0;
BEGIN
  IF NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Access denied';
  END IF;

  IF p_bill_id IS NULL OR p_lines IS NULL OR jsonb_array_length(p_lines) = 0 THEN
    RAISE EXCEPTION 'edit_purchase_bill needs a bill and at least one line';
  END IF;

  -- Lock the bill's rows so a concurrent settle or edit cannot interleave.
  PERFORM 1 FROM public.purchases
   WHERE tenant_id = p_tenant_id AND bill_id = p_bill_id AND deleted_at IS NULL
   FOR UPDATE;

  SELECT ARRAY_AGG(id ORDER BY created_at) INTO v_known
  FROM public.purchases
  WHERE tenant_id = p_tenant_id AND bill_id = p_bill_id AND deleted_at IS NULL;

  IF v_known IS NULL THEN
    RAISE EXCEPTION 'Bill % not found, or already deleted', p_bill_id;
  END IF;

  SELECT ARRAY_AGG(value->>'id') INTO v_ids FROM jsonb_array_elements(p_lines);

  -- Every submitted line must belong to this bill, and every line of the bill
  -- must be submitted. A partial payload would leave un-named lines on the old
  -- header -- the exact split this function exists to prevent.
  IF EXISTS (SELECT 1 FROM unnest(v_ids) x WHERE x <> ALL(v_known)) THEN
    RAISE EXCEPTION 'A submitted line does not belong to bill %', p_bill_id;
  END IF;
  IF EXISTS (SELECT 1 FROM unnest(v_known) x WHERE x <> ALL(v_ids)) THEN
    RAISE EXCEPTION 'Bill % has % lines but only % were submitted -- edit the whole bill or none of it',
      p_bill_id, array_length(v_known,1), array_length(v_ids,1);
  END IF;

  FOR v_line IN SELECT * FROM jsonb_array_elements(p_lines) LOOP
    PERFORM public.edit_purchase(
      p_purchase_id := v_line->>'id',
      p_tenant_id   := p_tenant_id,
      p_product_id  := v_line->>'product_id',
      p_supplier_id := p_supplier_id,
      p_quantity    := (v_line->>'quantity')::numeric,
      p_total_amount:= (v_line->>'total_amount')::numeric,
      p_unit_cost   := NULLIF(v_line->>'unit_cost','')::numeric,
      p_payment_type:= p_payment_type,
      p_date        := p_date,
      p_notes       := v_line->>'notes',
      p_user_id     := p_user_id,
      p_account_id  := p_account_id,
      -- The line's tax, when the client sent it. A client that sends none
      -- (an older app) leaves the saved tax untouched.
      p_taxable_amount := NULLIF(v_line->>'taxable_amount','')::numeric,
      p_tax_rate       := NULLIF(v_line->>'tax_rate','')::numeric,
      p_cgst_amount    := NULLIF(v_line->>'cgst_amount','')::numeric,
      p_sgst_amount    := NULLIF(v_line->>'sgst_amount','')::numeric,
      p_igst_amount    := NULLIF(v_line->>'igst_amount','')::numeric,
      p_itc_eligible   := NULLIF(v_line->>'itc_eligible','')::boolean,
      p_supplier_gstin := NULLIF(v_line->>'supplier_gstin',''),
      p_place_of_supply:= NULLIF(v_line->>'place_of_supply',''),
      -- 20270163: the bill's choice and the round-off on the line that
      -- carries it. Not sent (older apps): kept as saved.
      p_round_off      := NULLIF(v_line->>'round_off','')::numeric,
      p_prices_include_gst := NULLIF(v_line->>'prices_include_gst','')::boolean
    );
    v_count := v_count + 1;
  END LOOP;

  -- bill_no is bill-level and edit_purchase does not carry it. Keep the lines on
  -- one bill explicitly: the header moved for all of them together, so the
  -- grouping must not be re-derived from the new values.
  UPDATE public.purchases
     SET bill_no = NULLIF(p_bill_no, ''), bill_id = p_bill_id, updated_at = now()
   WHERE tenant_id = p_tenant_id AND bill_id = p_bill_id AND deleted_at IS NULL;

  -- A bill's round-offs add to at most 1.00 either way (20270163).
  IF abs((SELECT COALESCE(sum(round_off), 0) FROM public.purchases
           WHERE tenant_id = p_tenant_id AND bill_id = p_bill_id AND deleted_at IS NULL)) > 1.00 THEN
    RAISE EXCEPTION 'PURCHASE_ROUND_OFF_TOO_BIG: this bill''s round-offs add to more than 1.00 either way';
  END IF;

  RETURN jsonb_build_object('bill_id', p_bill_id, 'lines_updated', v_count);
END $function$;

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
$function$;

CREATE OR REPLACE FUNCTION public.write_off_batch(p_batch_id text, p_tenant_id uuid, p_reason text DEFAULT 'Expiry write-off'::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_product   text;
  v_qty       numeric;
  v_cost      numeric;
  v_loc       uuid;
  v_name      text;
  v_loss      numeric;
BEGIN
  IF NOT (is_global_admin() OR COALESCE(p_tenant_id = current_tenant_id(), false)) THEN
    RAISE EXCEPTION 'Access denied';
  END IF;

  SELECT product_id, qty_remaining, unit_cost, warehouse_id
    INTO v_product, v_qty, v_cost, v_loc
  FROM public.product_batches
  WHERE id = p_batch_id::uuid AND tenant_id = p_tenant_id
  FOR UPDATE;

  IF v_product IS NULL THEN
    RAISE EXCEPTION 'Batch % not found for tenant %', p_batch_id, p_tenant_id;
  END IF;

  IF COALESCE(v_qty,0) <= 0 THEN
    RETURN jsonb_build_object('written_off', 0, 'loss', 0, 'note', 'nothing remaining');
  END IF;

  IF v_loc IS NULL THEN
    SELECT id INTO v_loc FROM public.inventory_locations
    WHERE tenant_id = p_tenant_id AND type = 'WAREHOUSE' LIMIT 1;
  END IF;

  SELECT name INTO v_name FROM public.products WHERE id = v_product;
  v_loss := ROUND(v_qty * COALESCE(v_cost,0), 2);

  -- Remove the stock. The balance drop drives products.stock via its trigger.
  IF v_loc IS NOT NULL THEN
    UPDATE public.inventory_balances
       SET quantity = quantity - v_qty
     WHERE product_id = v_product AND location_id = v_loc AND tenant_id = p_tenant_id;
  END IF;

  UPDATE public.product_batches SET qty_remaining = 0 WHERE id = p_batch_id::uuid;

  INSERT INTO public.movement_log (id, date, product_id, product_name, type, quantity, reason, tenant_id, batch_id)
  VALUES (gen_random_uuid()::text, CURRENT_DATE, v_product, v_name, 'OUT', v_qty,
          p_reason || ' (batch ' || p_batch_id || ')', p_tenant_id, p_batch_id::uuid);

  -- Book the loss. Non-cash: it is stock shrinkage, not money leaving the till.
  IF v_loss > 0 THEN
    INSERT INTO public.expenses (id, tenant_id, category, amount, date, payment_method, note, gst_amount)
    VALUES (gen_random_uuid()::text, p_tenant_id, 'Inventory Write-off', v_loss,
            to_char(CURRENT_DATE,'YYYY-MM-DD'), 'ADJUSTMENT',
            p_reason || ' — ' || COALESCE(v_name,'item') || ' x' || v_qty, 0);
  END IF;

  PERFORM public.recompute_product_cost(p_tenant_id, v_product);

  RETURN jsonb_build_object('written_off', v_qty, 'loss', v_loss, 'product', v_name);
END;
$function$;

CREATE OR REPLACE FUNCTION public.bulk_add_products(p_tenant_id uuid, p_request_id text, p_rows jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  c_num     constant text := '^\s*-?[0-9]+(\.[0-9]+)?([eE][-+]?[0-9]+)?\s*$';
  v_user    text := (auth.uid())::text;
  v_row     jsonb;
  v_out     jsonb := '[]'::jsonb;
  v_id      text;
  v_name    text;
  v_barcode text;
  v_reason  text;
  v_sell    numeric;
  v_cost    numeric;
  v_stock   numeric;
  v_tax     numeric;
  v_owner   uuid;
  v_refused int := 0;
  v_saved   int := 0;
  v_names   text[] := '{}';
  v_codes   text[] := '{}';
  v_ids     text[] := '{}';
  v_status  text;
BEGIN
  -- IS DISTINCT FROM, not <>: a caller with no users row has a NULL tenant,
  -- and NULL <> x lets them through.
  IF p_tenant_id IS NULL OR (NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin()) THEN
    RAISE EXCEPTION 'Access denied';
  END IF;
  IF p_request_id IS NULL OR length(trim(p_request_id)) = 0 OR length(p_request_id) > 100 THEN
    RAISE EXCEPTION 'A request id is required' USING ERRCODE = '22023';
  END IF;
  IF p_rows IS NULL OR jsonb_typeof(p_rows) <> 'array' OR jsonb_array_length(p_rows) = 0 THEN
    RAISE EXCEPTION 'No rows to add' USING ERRCODE = '22023';
  END IF;
  IF jsonb_array_length(p_rows) > 500 THEN
    RAISE EXCEPTION 'At most 500 rows at a time (got %)', jsonb_array_length(p_rows) USING ERRCODE = '22023';
  END IF;

  -- Two grids of the same shop saving at once must not both pass the name and
  -- barcode checks for the same value.
  PERFORM pg_advisory_xact_lock(hashtext('bulk_add_products:' || p_tenant_id::text));

  -- A replay of a request that already ran: report, write nothing.
  IF EXISTS (SELECT 1 FROM public.processed_ops
              WHERE fn = 'bulk_add_products' AND op_id = p_tenant_id::text || ':' || p_request_id) THEN
    SELECT coalesce(jsonb_agg(jsonb_build_object(
             'id', r->>'id',
             'status', CASE WHEN p.id IS NOT NULL THEN 'saved' ELSE 'held' END,
             'reason', CASE WHEN p.id IS NULL THEN 'Not in this request when it was saved. Send it again.' END)
             ORDER BY ord), '[]'::jsonb)
      INTO v_out
      FROM jsonb_array_elements(p_rows) WITH ORDINALITY AS t(r, ord)
      LEFT JOIN public.products p ON p.id = r->>'id' AND p.tenant_id = p_tenant_id;
    RETURN jsonb_build_object('ok', true, 'duplicate', true,
      'saved', (SELECT count(*) FROM jsonb_array_elements(v_out) e WHERE e->>'status' = 'saved'),
      'refused', 0, 'rows', v_out);
  END IF;

  -- Pass 1: check every row, write nothing.
  FOR v_row IN SELECT r FROM jsonb_array_elements(p_rows) AS t(r) LOOP
    v_reason  := NULL;
    v_status  := 'ok';
    v_id      := nullif(trim(coalesce(v_row->>'id', '')), '');
    v_name    := nullif(trim(coalesce(v_row->>'name', '')), '');
    v_barcode := nullif(trim(coalesce(v_row->>'barcode', '')), '');

    IF v_id IS NULL OR length(v_id) > 100 THEN
      v_reason := 'Row has no id. Reload the page and try again.';
    ELSIF v_id = ANY (v_ids) THEN
      v_reason := 'The same row was sent twice.';
    ELSE
      SELECT tenant_id INTO v_owner FROM public.products WHERE id = v_id;
      IF FOUND AND v_owner = p_tenant_id THEN
        v_status := 'saved';              -- an earlier try already wrote it
      ELSIF FOUND THEN
        v_reason := 'This row id is already used. Reload the page and try again.';
      END IF;
    END IF;
    v_ids := v_ids || coalesce(v_id, '');

    IF v_reason IS NULL AND v_status = 'ok' THEN
      IF v_name IS NULL THEN
        v_reason := 'Product name is required.';
      ELSIF coalesce(v_row->>'sellingPrice', '') !~ c_num THEN
        v_reason := 'Selling price must be a number.';
      ELSIF coalesce(v_row->>'costPrice', '') !~ c_num THEN
        v_reason := 'Cost price must be a number.';
      ELSIF coalesce(nullif(v_row->>'stock', ''), '0') !~ c_num THEN
        v_reason := 'Opening stock must be a number.';
      ELSIF coalesce(nullif(v_row->>'taxRate', ''), '0') !~ c_num THEN
        v_reason := 'GST % must be a number.';
      ELSE
        v_sell  := (v_row->>'sellingPrice')::numeric;
        v_cost  := (v_row->>'costPrice')::numeric;
        v_stock := coalesce(nullif(v_row->>'stock', ''), '0')::numeric;
        v_tax   := coalesce(nullif(v_row->>'taxRate', ''), '0')::numeric;
        IF v_sell <= 0 THEN
          v_reason := 'Selling price must be more than 0.';
        ELSIF v_cost <= 0 THEN
          v_reason := 'Cost price must be more than 0.';
        ELSIF v_stock < 0 THEN
          v_reason := 'Opening stock cannot be below 0.';
        ELSIF v_tax < 0 OR v_tax > 100 THEN
          v_reason := 'GST % must be between 0 and 100.';
        ELSIF lower(v_name) = ANY (v_names) THEN
          v_reason := format('"%s" is in this grid twice.', v_name);
        ELSIF EXISTS (SELECT 1 FROM public.products
                       WHERE tenant_id = p_tenant_id AND deleted_at IS NULL
                         AND lower(trim(name)) = lower(v_name)) THEN
          v_reason := format('A product called "%s" is already in the shop.', v_name);
        ELSIF v_barcode IS NOT NULL AND v_barcode = ANY (v_codes) THEN
          v_reason := format('Barcode %s is in this grid twice.', v_barcode);
        ELSIF v_barcode IS NOT NULL AND EXISTS (
                SELECT 1 FROM public.products
                 WHERE tenant_id = p_tenant_id AND deleted_at IS NULL AND barcode = v_barcode) THEN
          v_reason := format('Barcode %s is already on another product.', v_barcode);
        END IF;
      END IF;
      IF v_reason IS NULL THEN
        v_names := v_names || lower(v_name);
        IF v_barcode IS NOT NULL THEN v_codes := v_codes || v_barcode; END IF;
      END IF;
    END IF;

    IF v_reason IS NOT NULL THEN
      v_status := 'refused';
      v_refused := v_refused + 1;
    END IF;
    v_out := v_out || jsonb_build_object('id', v_id, 'status', v_status, 'reason', v_reason);
  END LOOP;

  IF v_refused > 0 THEN
    -- Nothing written, nothing claimed. Rows that would have saved say so.
    SELECT jsonb_agg(CASE WHEN e->>'status' = 'ok'
                          THEN e || jsonb_build_object('status', 'held',
                                    'reason', 'Not saved yet: fix or clear the refused rows, then add again.')
                          ELSE e END ORDER BY ord)
      INTO v_out FROM jsonb_array_elements(v_out) WITH ORDINALITY AS t(e, ord);
    RETURN jsonb_build_object('ok', false, 'duplicate', false, 'saved', 0,
                              'refused', v_refused, 'rows', v_out);
  END IF;

  INSERT INTO public.processed_ops (fn, op_id, tenant_id)
  VALUES ('bulk_add_products', p_tenant_id::text || ':' || p_request_id, p_tenant_id);

  -- Pass 2: write. Only rows that passed and are not already saved.
  FOR v_row IN
    SELECT r FROM jsonb_array_elements(p_rows) WITH ORDINALITY AS t(r, ord)
     WHERE NOT EXISTS (SELECT 1 FROM public.products p
                        WHERE p.id = trim(r->>'id') AND p.tenant_id = p_tenant_id)
     ORDER BY ord
  LOOP
    v_id    := trim(v_row->>'id');
    v_cost  := (v_row->>'costPrice')::numeric;
    v_stock := coalesce(nullif(v_row->>'stock', ''), '0')::numeric;

    INSERT INTO public.products
      (id, tenant_id, name, category, "sellingPrice", "costPrice", "taxRate",
       unit, hsn_code, barcode)
    VALUES
      (v_id, p_tenant_id, trim(v_row->>'name'),
       coalesce(nullif(trim(v_row->>'category'), ''), 'Other'),
       (v_row->>'sellingPrice')::numeric, v_cost,
       coalesce(nullif(v_row->>'taxRate', ''), '0')::numeric,
       coalesce(nullif(trim(v_row->>'unit'), ''), 'pcs'),
       nullif(trim(coalesce(v_row->>'hsn_code', '')), ''),
       nullif(trim(coalesce(v_row->>'barcode', '')), ''));

    -- The importer's call, unchanged: balance + movement + cost batch, and
    -- recompute_product_cost for costPrice. Quantity 0 still writes the
    -- balance row.
    PERFORM public.adjust_inventory_atomic(
      v_id, NULL, v_stock, 'Opening stock (bulk add)', coalesce(v_user, 'system'),
      p_tenant_id, NULL, p_request_id, 'BULK_ADD', true, v_cost);
    v_saved := v_saved + 1;
  END LOOP;

  SELECT jsonb_agg(e || jsonb_build_object('status', 'saved') ORDER BY ord)
    INTO v_out FROM jsonb_array_elements(v_out) WITH ORDINALITY AS t(e, ord);
  RETURN jsonb_build_object('ok', true, 'duplicate', false,
                            'saved', jsonb_array_length(v_out), 'written', v_saved,
                            'refused', 0, 'rows', v_out);
END;
$function$;
