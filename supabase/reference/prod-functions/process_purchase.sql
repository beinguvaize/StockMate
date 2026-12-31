CREATE OR REPLACE FUNCTION public.process_purchase(p_id text, p_product_id text, p_quantity numeric, p_total_amount numeric, p_supplier_id text, p_payment_type text, p_date text, p_notes text, p_user_id text, p_location_id uuid DEFAULT NULL::uuid, p_tenant_id uuid DEFAULT NULL::uuid, p_bill_no text DEFAULT NULL::text, p_paid_amount numeric DEFAULT NULL::numeric, p_taxable_amount numeric DEFAULT NULL::numeric, p_tax_rate numeric DEFAULT NULL::numeric, p_cgst_amount numeric DEFAULT NULL::numeric, p_sgst_amount numeric DEFAULT NULL::numeric, p_igst_amount numeric DEFAULT NULL::numeric, p_itc_eligible boolean DEFAULT NULL::boolean, p_supplier_gstin text DEFAULT NULL::text, p_place_of_supply text DEFAULT NULL::text, p_round_off numeric DEFAULT NULL::numeric, p_prices_include_gst boolean DEFAULT NULL::boolean)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_tenant_id UUID;
  v_user_tenant UUID;
  v_is_admin BOOLEAN;
  v_target_location UUID;
  v_supplier_name TEXT;
  v_supplier_gstin TEXT;
  v_unit_cost NUMERIC;
  v_received_date DATE;
  v_has_tax BOOLEAN;
  v_tax NUMERIC;
  v_reg TEXT;
  v_mode TEXT;
  v_shop_gstin TEXT;
  v_itc BOOLEAN;
  v_stock_amount NUMERIC;
  v_bill_round NUMERIC;
  v_line public.purchases;
BEGIN
  -- caller check (20270209): the login named in p_user_id must be a login of the caller's own shop
  IF p_user_id IS NOT NULL AND NOT public.is_global_admin()
     AND NOT EXISTS (SELECT 1 FROM public.users cc_u
                      WHERE cc_u.id = p_user_id::text AND cc_u.tenant_id = public.current_tenant_id()) THEN
    RAISE EXCEPTION 'Access denied';
  END IF;
  IF NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Access denied';
  END IF;

  SELECT tenant_id, (roles @> ARRAY['GLOBAL_ADMIN']::text[])
    INTO v_user_tenant, v_is_admin
  FROM public.users WHERE id = p_user_id LIMIT 1;

  IF p_tenant_id IS NOT NULL AND COALESCE(v_is_admin, FALSE) THEN
    v_tenant_id := p_tenant_id;
  ELSE
    v_tenant_id := v_user_tenant;
  END IF;

  IF v_tenant_id IS NULL THEN
    RAISE EXCEPTION 'Tenant Resolution Failed: User % has no assigned tenant.', p_user_id;
  END IF;

  IF p_location_id IS NOT NULL THEN
    v_target_location := p_location_id;
  ELSE
    SELECT id INTO v_target_location FROM public.inventory_locations
    WHERE tenant_id = v_tenant_id AND type = 'WAREHOUSE' LIMIT 1;
  END IF;

  SELECT name, gstin INTO v_supplier_name, v_supplier_gstin
  FROM public.suppliers
  WHERE id = p_supplier_id AND tenant_id = v_tenant_id
  LIMIT 1;

  -- Tax on the line: all of it or none of it.
  v_has_tax := p_tax_rate IS NOT NULL OR p_taxable_amount IS NOT NULL
            OR p_cgst_amount IS NOT NULL OR p_sgst_amount IS NOT NULL OR p_igst_amount IS NOT NULL;

  IF v_has_tax THEN
    IF p_tax_rate IS NULL OR p_taxable_amount IS NULL THEN
      RAISE EXCEPTION 'PURCHASE_TAX_INCOMPLETE: a line with tax needs both its rate and its taxable value';
    END IF;
    IF p_tax_rate < 0 OR p_tax_rate > 100 OR p_taxable_amount < 0
       OR COALESCE(p_cgst_amount, 0) < 0 OR COALESCE(p_sgst_amount, 0) < 0 OR COALESCE(p_igst_amount, 0) < 0 THEN
      RAISE EXCEPTION 'PURCHASE_TAX_INVALID: rate must be 0-100 and no figure may be negative';
    END IF;
    IF COALESCE(p_igst_amount, 0) > 0 AND (COALESCE(p_cgst_amount, 0) + COALESCE(p_sgst_amount, 0)) > 0 THEN
      RAISE EXCEPTION 'PURCHASE_TAX_INVALID: a line is either IGST or CGST+SGST, not both';
    END IF;
    v_tax := COALESCE(p_cgst_amount, 0) + COALESCE(p_sgst_amount, 0) + COALESCE(p_igst_amount, 0);
    IF abs(v_tax - round(p_taxable_amount * p_tax_rate / 100, 2)) > 0.05 THEN
      RAISE EXCEPTION 'PURCHASE_TAX_MISMATCH: tax % is not % %% of %', v_tax, p_tax_rate, p_taxable_amount;
    END IF;
    IF p_taxable_amount > COALESCE(p_total_amount, 0) - COALESCE(p_round_off, 0) + 0.05 THEN
      RAISE EXCEPTION 'PURCHASE_TAX_INVALID: taxable value % is more than the line amount %', p_taxable_amount, p_total_amount;
    END IF;

    -- The GSTIN on the bill: what the caller saw, else the supplier on file.
    v_supplier_gstin := upper(regexp_replace(COALESCE(NULLIF(trim(p_supplier_gstin), ''), v_supplier_gstin, ''), '\s', '', 'g'));
    IF v_supplier_gstin !~ '^[0-9]{2}[A-Z]{5}[0-9]{4}[A-Z][0-9A-Z]Z[0-9A-Z]$' THEN
      v_supplier_gstin := NULL;
    END IF;

    -- Same rule as gstDocument.resolveRegistrationType on the web. Read
    -- through to_jsonb because gst_registration_type is not on production
    -- yet (it ships with the invoice-compliance work); absent reads as NULL.
    SELECT upper(COALESCE(to_jsonb(bp) ->> 'gst_registration_type', '')),
           upper(COALESCE(bp.tax_mode, '')), trim(COALESCE(bp.gst_no, ''))
      INTO v_reg, v_mode, v_shop_gstin
      FROM public.business_profile bp WHERE bp.tenant_id = v_tenant_id
     ORDER BY bp.updated_at DESC NULLS LAST LIMIT 1;
    IF COALESCE(v_reg, '') NOT IN ('REGULAR', 'COMPOSITION', 'UNREGISTERED') THEN
      v_reg := CASE WHEN COALESCE(v_mode, '') = 'NONE' OR COALESCE(v_shop_gstin, '') = '' THEN 'UNREGISTERED' ELSE 'REGULAR' END;
    END IF;
    v_itc := COALESCE(p_itc_eligible, TRUE) AND v_reg = 'REGULAR' AND v_supplier_gstin IS NOT NULL;
  ELSE
    v_supplier_gstin := NULL;
    v_itc := NULL;
  END IF;

  -- purchase_bill_total_with_gst (20270163): the round-off, and a line from
  -- an app that knows "Prices on the bill are" must add up: its total is
  -- the taxable value plus the GST (plus the round-off it carries).
  IF p_round_off IS NOT NULL AND abs(p_round_off) > 1.00 THEN
    RAISE EXCEPTION 'PURCHASE_ROUND_OFF_TOO_BIG: a bill''s round-off can be at most 1.00 either way (got %)', p_round_off;
  END IF;
  IF v_has_tax AND p_prices_include_gst IS NOT NULL
     AND abs(COALESCE(p_total_amount, 0) - COALESCE(p_round_off, 0) - (round(p_taxable_amount, 2) + v_tax)) > 0.05 THEN
    RAISE EXCEPTION 'PURCHASE_TOTAL_MISMATCH: line total % is not its taxable value % plus GST %', p_total_amount, p_taxable_amount, v_tax;
  END IF;

  -- stock_rows_in_one_order (20270272): the item's stock row, then the item, before the line, its
  -- batch and the cost: a sale's order (20270262). The row is made at 0 when it has none.
  IF p_product_id IS NOT NULL THEN
    INSERT INTO public.inventory_balances (location_id, product_id, quantity, tenant_id)
    SELECT v_target_location, p.id, 0, v_tenant_id FROM public.products p
     WHERE p.id = p_product_id AND v_target_location IS NOT NULL AND p_quantity >= 0 ON CONFLICT DO NOTHING;
    PERFORM 1 FROM public.inventory_balances WHERE location_id = v_target_location AND product_id = p_product_id FOR UPDATE;
    PERFORM 1 FROM public.products WHERE id = p_product_id FOR NO KEY UPDATE;
  END IF;

  -- product_id dropped from this INSERT: linked_product_id is the only
  -- product reference now.
  INSERT INTO public.purchases (
    id, total_amount, date, linked_product_id,
    supplier_id, supplier_name, payment_type, notes, quantity, tenant_id, status, bill_no, paid_amount,
    taxable_amount, tax_rate, cgst_amount, sgst_amount, igst_amount, itc_eligible, supplier_gstin, place_of_supply, prices_include_gst, round_off
  )
  VALUES (
    p_id, p_total_amount, p_date, p_product_id,
    p_supplier_id, v_supplier_name, p_payment_type, p_notes, p_quantity, v_tenant_id, 'RECEIVED', p_bill_no, CASE WHEN p_paid_amount IS NOT NULL THEN GREATEST(0, LEAST(p_paid_amount, p_total_amount)) WHEN UPPER(COALESCE(p_payment_type, '')) IN ('CREDIT', 'UDHAAR', 'POST-CAPITAL') THEN 0 ELSE p_total_amount END,
    CASE WHEN v_has_tax THEN round(p_taxable_amount, 2) END,
    CASE WHEN v_has_tax THEN p_tax_rate END,
    CASE WHEN v_has_tax THEN round(COALESCE(p_cgst_amount, 0), 2) END,
    CASE WHEN v_has_tax THEN round(COALESCE(p_sgst_amount, 0), 2) END,
    CASE WHEN v_has_tax THEN round(COALESCE(p_igst_amount, 0), 2) END,
    v_itc,
    v_supplier_gstin,
    CASE WHEN v_has_tax THEN NULLIF(trim(p_place_of_supply), '') END,
    p_prices_include_gst,
    NULLIF(round(COALESCE(p_round_off, 0), 2), 0)
  );

  -- A bill's round-offs add to at most 1.00 either way (20270163).
  IF COALESCE(p_round_off, 0) <> 0 THEN
    SELECT COALESCE(sum(b.round_off), 0) INTO v_bill_round
      FROM public.purchases b
     WHERE b.tenant_id = v_tenant_id AND b.deleted_at IS NULL
       AND b.bill_id = (SELECT n.bill_id FROM public.purchases n WHERE n.id = p_id AND n.tenant_id = v_tenant_id);
    IF abs(v_bill_round) > 1.00 THEN
      RAISE EXCEPTION 'PURCHASE_ROUND_OFF_TOO_BIG: this bill''s round-off would be % (at most 1.00 either way)', v_bill_round;
    END IF;
  END IF;

  IF p_product_id IS NOT NULL AND p_quantity > 0 THEN
    -- Stock cost, per unit (20270163), from the line as saved: before GST
    -- exactly when its GST is claimed back (purchase_line_input_gst, the
    -- rule the GL split uses), else what it paid; never the round-off. A
    -- line from an older app (no basis, no round-off) costs total_amount, as
    -- before.
    SELECT * INTO v_line FROM public.purchases WHERE id = p_id AND tenant_id = v_tenant_id;
    v_stock_amount := public.purchase_line_stock_amount(v_line);
    v_unit_cost := v_stock_amount::numeric / p_quantity::numeric;
    BEGIN
      v_received_date := p_date::date;
    EXCEPTION WHEN OTHERS THEN
      v_received_date := CURRENT_DATE;
    END;

    INSERT INTO public.product_batches
      (tenant_id, product_id, purchase_id, supplier_id, received_date,
       unit_cost, qty_received, qty_remaining, note)
    VALUES
      (v_tenant_id, p_product_id, p_id, p_supplier_id, v_received_date,
       ROUND(v_unit_cost, 4), p_quantity, p_quantity, p_notes);

    PERFORM public.recompute_product_cost(v_tenant_id, p_product_id);
  END IF;

  IF p_product_id IS NOT NULL AND v_target_location IS NOT NULL THEN
    PERFORM public.adjust_inventory_atomic(
        p_product_id,
        v_target_location,
        p_quantity,
        'Purchase: ' || p_id,
        p_user_id,
        v_tenant_id
    );
  END IF;

  IF (p_total_amount - (CASE WHEN p_paid_amount IS NOT NULL THEN GREATEST(0, LEAST(p_paid_amount, p_total_amount)) WHEN UPPER(COALESCE(p_payment_type, '')) IN ('CREDIT', 'UDHAAR', 'POST-CAPITAL') THEN 0 ELSE p_total_amount END)) > 0 THEN
    UPDATE public.suppliers
       SET balance = COALESCE(balance, 0) + (p_total_amount - (CASE WHEN p_paid_amount IS NOT NULL THEN GREATEST(0, LEAST(p_paid_amount, p_total_amount)) WHEN UPPER(COALESCE(p_payment_type, '')) IN ('CREDIT', 'UDHAAR', 'POST-CAPITAL') THEN 0 ELSE p_total_amount END))
     WHERE id = p_supplier_id
       AND tenant_id = v_tenant_id;
  END IF;
END;
$function$
