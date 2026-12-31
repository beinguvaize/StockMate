CREATE OR REPLACE FUNCTION public.process_purchase(p_id text, p_product_id text, p_quantity numeric, p_total_amount numeric, p_supplier_id text, p_payment_type text, p_date text, p_notes text, p_user_id text, p_location_id uuid DEFAULT NULL::uuid, p_tenant_id uuid DEFAULT NULL::uuid, p_bill_no text DEFAULT NULL::text, p_paid_amount numeric DEFAULT NULL::numeric, p_taxable_amount numeric DEFAULT NULL::numeric, p_tax_rate numeric DEFAULT NULL::numeric, p_cgst_amount numeric DEFAULT NULL::numeric, p_sgst_amount numeric DEFAULT NULL::numeric, p_igst_amount numeric DEFAULT NULL::numeric, p_itc_eligible boolean DEFAULT NULL::boolean, p_supplier_gstin text DEFAULT NULL::text, p_place_of_supply text DEFAULT NULL::text, p_paid_method text DEFAULT NULL::text, p_paid_account_id text DEFAULT NULL::text)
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
  v_owed NUMERIC;
  v_paid NUMERIC;
  v_credit BOOLEAN;
  v_pay_method TEXT;
  v_pay_date DATE;
  v_paid_acc TEXT;
  v_paid_acc_ok TEXT;
BEGIN
  IF p_tenant_id <> public.current_tenant_id() AND NOT public.is_global_admin() THEN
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
    IF p_taxable_amount > COALESCE(p_total_amount, 0) + 0.05 THEN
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

  -- What the supplier is owed: the same rule trg_purchases_amount_owed
  -- applies to the row, on the same rounded figures. GST on top of an
  -- exclusive line is owed; everything else owes the line amount as before.
  v_owed := COALESCE(public.purchase_amount_owed(
              p_total_amount,
              CASE WHEN v_has_tax THEN round(p_taxable_amount, 2) END,
              CASE WHEN v_has_tax THEN p_tax_rate END,
              CASE WHEN v_has_tax THEN round(COALESCE(p_cgst_amount, 0), 2) END,
              CASE WHEN v_has_tax THEN round(COALESCE(p_sgst_amount, 0), 2) END,
              CASE WHEN v_has_tax THEN round(COALESCE(p_igst_amount, 0), 2) END),
            p_total_amount);
  -- What was paid now: a stated part payment (never more than owed), nothing
  -- on credit, else the whole amount owed.
  v_paid := CASE WHEN p_paid_amount IS NOT NULL THEN GREATEST(0, LEAST(p_paid_amount, v_owed))
                 WHEN UPPER(COALESCE(p_payment_type, '')) IN ('CREDIT', 'UDHAAR', 'POST-CAPITAL') THEN 0
                 ELSE v_owed END;

  -- The exact account the money leaves from (20261209), when the caller
  -- names one. Checked here, before anything is written, against the way it
  -- is paid: the account must be this shop's, not deleted, and of the right
  -- kind (purchase_paid_account refuses in plain words otherwise). A credit
  -- bill with money down pays by p_paid_method (CASH when unsaid); a paid-now
  -- bill by its payment type. A credit bill with nothing paid moves no money,
  -- so an account sent with it is not used. None sent: the shop's default
  -- account for the method, exactly as before.
  v_paid_acc := NULLIF(trim(COALESCE(p_paid_account_id, '')), '');
  IF v_paid_acc IS NOT NULL THEN
    IF UPPER(COALESCE(p_payment_type, '')) IN ('CREDIT', 'UDHAAR', 'POST-CAPITAL') THEN
      IF v_paid > 0 THEN
        PERFORM public.purchase_paid_account(v_tenant_id,
          UPPER(COALESCE(NULLIF(trim(p_paid_method), ''), 'CASH')), v_paid_acc, true);
        v_paid_acc_ok := v_paid_acc;
      END IF;
    ELSE
      PERFORM public.purchase_paid_account(v_tenant_id, p_payment_type, v_paid_acc, true);
      v_paid_acc_ok := v_paid_acc;
    END IF;
  END IF;

  -- product_id dropped from this INSERT: linked_product_id is the only
  -- product reference now. amount_owed is set by its trigger.
  INSERT INTO public.purchases (
    id, total_amount, date, linked_product_id,
    supplier_id, supplier_name, payment_type, notes, quantity, tenant_id, status, bill_no, paid_amount,
    taxable_amount, tax_rate, cgst_amount, sgst_amount, igst_amount, itc_eligible, supplier_gstin, place_of_supply,
    paid_account_id
  )
  VALUES (
    p_id, p_total_amount, p_date, p_product_id,
    p_supplier_id, v_supplier_name, p_payment_type, p_notes, p_quantity, v_tenant_id, 'RECEIVED', p_bill_no, v_paid,
    CASE WHEN v_has_tax THEN round(p_taxable_amount, 2) END,
    CASE WHEN v_has_tax THEN p_tax_rate END,
    CASE WHEN v_has_tax THEN round(COALESCE(p_cgst_amount, 0), 2) END,
    CASE WHEN v_has_tax THEN round(COALESCE(p_sgst_amount, 0), 2) END,
    CASE WHEN v_has_tax THEN round(COALESCE(p_igst_amount, 0), 2) END,
    v_itc,
    v_supplier_gstin,
    CASE WHEN v_has_tax THEN NULLIF(trim(p_place_of_supply), '') END,
    -- a paid-now bill's own account; its OUT trigger posts from it
    CASE WHEN NOT UPPER(COALESCE(p_payment_type, '')) IN ('CREDIT', 'UDHAAR', 'POST-CAPITAL') THEN v_paid_acc_ok END
  );

  IF p_product_id IS NOT NULL AND p_quantity > 0 THEN
    -- Stock cost: the line amount as sent, per unit. Unchanged by the tax.
    v_unit_cost := p_total_amount::numeric / p_quantity::numeric;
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

  IF (v_owed - v_paid) > 0 THEN
    UPDATE public.suppliers
       SET balance = COALESCE(balance, 0) + (v_owed - v_paid)
     WHERE id = p_supplier_id
       AND tenant_id = v_tenant_id;
  END IF;

  -- Money handed over WITH a credit bill (a part payment, or a credit bill
  -- paid in full at entry). It used to live only in paid_amount: no cash/bank
  -- OUT, no GL payment, so the books said the whole bill was still payable.
  -- It is now recorded the one way money leaves for a supplier: a
  -- supplier_payments row against this line, whose own triggers post the
  -- cash/bank OUT (trg_supplier_payments_post_ledger) and Dr Payables /
  -- Cr Cash (trg_gl_supplier_payments). paid_amount and the supplier balance
  -- were set above exactly as before, so the row is inserted directly rather
  -- than through settle_purchase_payment, which would move them a second time.
  -- The id is fixed (<line>-PAY): a retry of the same save is refused by the
  -- purchases primary key before it gets here, and the id cannot be paid twice.
  -- A paid-now bill (CASH/BANK/UPI) is unchanged: trg_purchases_post_ledger
  -- posts its OUT, and no payment row is made for it.
  v_credit := UPPER(COALESCE(p_payment_type, '')) IN ('CREDIT', 'UDHAAR', 'POST-CAPITAL');
  IF v_credit AND v_paid > 0 THEN
    -- The account the user paid from. A caller that does not say (an older
    -- web build, the phone today) pays from the shop's default cash account,
    -- which is what a payment with method CASH posts to.
    v_pay_method := UPPER(COALESCE(NULLIF(trim(p_paid_method), ''), 'CASH'));
    IF v_pay_method NOT IN ('CASH', 'BANK', 'UPI', 'CHEQUE', 'CARD') THEN
      RAISE EXCEPTION 'PURCHASE_PAID_METHOD_INVALID: % is not a way to pay (CASH, BANK, UPI, CHEQUE, CARD)', p_paid_method;
    END IF;
    BEGIN
      v_pay_date := p_date::date;
    EXCEPTION WHEN OTHERS THEN
      v_pay_date := CURRENT_DATE;
    END;
    INSERT INTO public.supplier_payments
      (id, tenant_id, supplier_id, supplier_name, amount, payment_method, date, note, purchase_id, account_id)
    VALUES
      (p_id || '-PAY', v_tenant_id, COALESCE(p_supplier_id, ''), v_supplier_name, v_paid, v_pay_method,
       v_pay_date, 'Paid with the bill', p_id, v_paid_acc_ok);
  END IF;
END;
$function$
