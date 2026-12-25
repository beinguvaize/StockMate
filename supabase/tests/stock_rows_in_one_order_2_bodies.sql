-- Production's bodies of the purchase, purchase return and production functions (read 24 Dec 2026),
-- for stock_rows_in_one_order_2_local.sh, which checks their md5. The other three of 20270272's six are
-- built from their migrations there. Never apply this file to a shared database.

CREATE OR REPLACE FUNCTION public.purchase_line_input_gst(p purchases)
 RETURNS numeric
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- purchase_bill_total_with_gst (20270163). The GST on this line that the shop
-- claims back as input tax credit, else 0. Only a line saved by an app that
-- asked "Prices on the bill are" (its total holds the GST), whose saved
-- verdict says ITC is claimable (a REGULAR shop, a supplier with a valid
-- GSTIN: purchase_line_tax_verdict), with a positive total. Never more than
-- the total.
SELECT CASE
         WHEN COALESCE(p.total_amount, 0) > 0
          AND p.prices_include_gst IS NOT NULL
          AND p.itc_eligible IS TRUE
         THEN LEAST(p.total_amount, GREATEST(0, ROUND(COALESCE(p.cgst_amount, 0) + COALESCE(p.sgst_amount, 0)
                                                      + COALESCE(p.igst_amount, 0), 2)))
         ELSE 0
       END
$function$
;

CREATE OR REPLACE FUNCTION public.purchase_line_stock_amount(p purchases)
 RETURNS numeric
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- purchase_bill_total_with_gst (20270163). Divided by the quantity by the
-- caller. What the line paid, less its round-off, less the GST claimed back
-- (purchase_line_input_gst): before GST when the GST goes to 1250, the full
-- amount paid otherwise. A line with no input GST and no round-off (every
-- line an older app saves) costs total_amount, production's rule.
SELECT COALESCE(p.total_amount, 0) - COALESCE(p.round_off, 0) - public.purchase_line_input_gst(p)
$function$
;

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
;

CREATE OR REPLACE FUNCTION public.process_purchase_return(p_id text, p_tenant_id uuid, p_purchase_id text, p_supplier_id uuid, p_supplier_name text, p_product_id text, p_product_name text, p_quantity numeric, p_unit_price numeric, p_total_amount numeric, p_reason text, p_date date, p_location_id uuid DEFAULT NULL::uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_target_location uuid := p_location_id;
  v_left            numeric := COALESCE(p_quantity, 0);
  v_available       numeric;
  v_take            numeric;
  r                 record;
BEGIN
  IF NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Access denied';
  END IF;

  IF v_target_location IS NULL THEN
    SELECT id INTO v_target_location
    FROM public.inventory_locations
    WHERE tenant_id = p_tenant_id AND type = 'WAREHOUSE'
    ORDER BY created_at ASC NULLS LAST
    LIMIT 1;
  END IF;

  -- ── Batches ───────────────────────────────────────────────────────────────
  -- Prefer the batch this very purchase created; that is the stock being sent
  -- back. Fall back to oldest-first across the product only when the return is
  -- not tied to a purchase, which matches how FIFO consumes.
  IF p_product_id IS NOT NULL AND v_left > 0 THEN
    SELECT COALESCE(SUM(qty_remaining), 0) INTO v_available
    FROM public.product_batches
    WHERE tenant_id = p_tenant_id AND product_id = p_product_id
      AND deleted_at IS NULL
      AND (p_purchase_id IS NULL OR purchase_id = p_purchase_id);

    IF v_available < v_left THEN
      RAISE EXCEPTION
        'Cannot return % of %: only % remain%s from this purchase — the rest has already been sold',
        v_left, COALESCE(p_product_name, p_product_id), v_available,
        CASE WHEN v_available = 1 THEN '' ELSE '' END;
    END IF;

    FOR r IN
      SELECT id, qty_remaining
      FROM public.product_batches
      WHERE tenant_id = p_tenant_id AND product_id = p_product_id
        AND deleted_at IS NULL AND qty_remaining > 0
        AND (p_purchase_id IS NULL OR purchase_id = p_purchase_id)
      ORDER BY received_date ASC NULLS LAST, created_at ASC
      FOR UPDATE
    LOOP
      EXIT WHEN v_left <= 0;
      v_take := LEAST(r.qty_remaining, v_left);
      UPDATE public.product_batches
         SET qty_remaining = qty_remaining - v_take, updated_at = now()
       WHERE id = r.id;
      v_left := v_left - v_take;
    END LOOP;
  END IF;

  INSERT INTO public.purchase_returns (
    id, tenant_id, purchase_id, supplier_id, supplier_name,
    product_id, product_name, quantity, unit_price, total_amount, reason, date
  ) VALUES (
    p_id, p_tenant_id, p_purchase_id, p_supplier_id, p_supplier_name,
    p_product_id, p_product_name, p_quantity, p_unit_price, p_total_amount, p_reason, p_date
  );

  -- Goods went back, so we owe the supplier that much less. Without this the
  -- credit note reduces the bill due when it is offset while the balance stays
  -- put, and the two disagree from then on.
  UPDATE public.suppliers
     SET balance = COALESCE(balance,0) - COALESCE(p_total_amount,0),
         updated_at = now()
   WHERE id = p_supplier_id::text AND tenant_id = p_tenant_id;

  IF p_product_id IS NOT NULL AND p_quantity > 0 THEN
    -- products.stock is derived from inventory_balances by trg_sync_product_stock;
    -- a second writer here would double-count the movement.
    PERFORM public.adjust_inventory_atomic(
      p_product_id, v_target_location, -p_quantity,
      'Purchase Return: ' || p_id, NULL, p_tenant_id
    );
  END IF;
END;
$function$
;

CREATE OR REPLACE FUNCTION public.complete_production_order(p_order_id uuid, p_tenant_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_order         public.production_orders;
  v_mat           record;
  v_material_cost numeric := 0;
  v_other_cost    numeric := 0;
  v_total         numeric;
  v_unit          numeric;
  v_avail         numeric;
  v_cost          numeric;
BEGIN
  IF NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Access denied';
  END IF;
  SELECT * INTO v_order FROM public.production_orders
   WHERE id = p_order_id AND tenant_id = p_tenant_id;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Production order not found');
  END IF;
  IF v_order.status = 'COMPLETED' THEN
    RETURN jsonb_build_object('success', false, 'error', 'Order already completed');
  END IF;
  IF COALESCE(v_order.qty_produced, 0) <= 0 THEN
    RETURN jsonb_build_object('success', false, 'error', 'Quantity produced must be greater than 0');
  END IF;

  FOR v_mat IN
    SELECT id, raw_product_id, qty_consumed FROM public.production_order_materials
    WHERE production_order_id = p_order_id
  LOOP
    SELECT COALESCE(SUM(quantity), 0) INTO v_avail
    FROM public.inventory_balances
    WHERE product_id = v_mat.raw_product_id AND tenant_id = p_tenant_id;
    IF v_avail < v_mat.qty_consumed THEN
      RETURN jsonb_build_object('success', false,
        'error', format('Insufficient stock for a raw material (need %s, have %s)',
          v_mat.qty_consumed, v_avail));
    END IF;
  END LOOP;

  FOR v_mat IN
    SELECT id, raw_product_id, qty_consumed FROM public.production_order_materials
    WHERE production_order_id = p_order_id
  LOOP
    SELECT COALESCE("costPrice", 0) INTO v_cost FROM public.products WHERE id = v_mat.raw_product_id;
    v_cost := COALESCE(v_cost, 0);

    PERFORM public.adjust_inventory_atomic(
      p_product_id  := v_mat.raw_product_id,
      p_location_id := NULL,
      p_amount      := -v_mat.qty_consumed,
      p_reason      := 'Production consume',
      p_tenant_id   := p_tenant_id
    );

    UPDATE public.production_order_materials
       SET unit_cost_at_build = v_cost,
           line_cost = v_cost * v_mat.qty_consumed
     WHERE id = v_mat.id;

    v_material_cost := v_material_cost + (v_cost * v_mat.qty_consumed);
  END LOOP;

  SELECT COALESCE(SUM(amount), 0) INTO v_other_cost
  FROM public.production_costs WHERE production_order_id = p_order_id;

  v_total := v_material_cost + v_other_cost;
  v_unit  := v_total / v_order.qty_produced;

  PERFORM public.adjust_inventory_atomic(
    p_product_id  := v_order.finished_product_id,
    p_location_id := NULL,
    p_amount      := v_order.qty_produced,
    p_reason      := 'Production output',
    p_tenant_id   := p_tenant_id
  );

  INSERT INTO public.product_batches
    (product_id, tenant_id, unit_cost, qty_received, qty_remaining, received_date, manufacturing_date, note)
  VALUES
    (v_order.finished_product_id, p_tenant_id, v_unit, v_order.qty_produced, v_order.qty_produced,
     current_date, current_date, 'Manufactured');

  UPDATE public.production_orders
     SET material_cost = v_material_cost,
         other_cost    = v_other_cost,
         total_cost    = v_total,
         unit_cost     = v_unit,
         status        = 'COMPLETED'
   WHERE id = p_order_id;

  RETURN jsonb_build_object('success', true,
    'material_cost', v_material_cost, 'other_cost', v_other_cost,
    'total_cost', v_total, 'unit_cost', v_unit);
END;
$function$
;
