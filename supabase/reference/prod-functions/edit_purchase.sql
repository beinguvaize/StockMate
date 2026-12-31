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

  -- sums_after_the_wait (20270277): the bills that sold from this purchase, before the stock rows. A
  -- new cost is written on them below, and a void holds its bill before it asks for the stock.
  PERFORM public._hold_bills_of_purchases(p_tenant_id, ARRAY[p_purchase_id]);

  -- same_document_waits (20270274): the stock row of the item before and after this edit, then the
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
$function$
