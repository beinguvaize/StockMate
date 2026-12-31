
DECLARE
  v_tax  numeric;
  v_reg  text;
  v_mode text;
  v_shop text;
  v_g    text;
BEGIN
  has_tax := p_tax_rate IS NOT NULL OR p_taxable_amount IS NOT NULL
          OR p_cgst_amount IS NOT NULL OR p_sgst_amount IS NOT NULL OR p_igst_amount IS NOT NULL;
  IF NOT has_tax THEN
    RETURN;
  END IF;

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

  SELECT s.gstin INTO v_g FROM public.suppliers s
   WHERE s.id = p_supplier_id AND s.tenant_id = p_tenant_id LIMIT 1;
  supplier_gstin := upper(regexp_replace(COALESCE(NULLIF(trim(p_supplier_gstin), ''), v_g, ''), '\s', '', 'g'));
  IF supplier_gstin !~ '^[0-9]{2}[A-Z]{5}[0-9]{4}[A-Z][0-9A-Z]Z[0-9A-Z]$' THEN
    supplier_gstin := NULL;
  END IF;

  -- Same rule as gstDocument.resolveRegistrationType; to_jsonb because
  -- gst_registration_type is not on production yet.
  SELECT upper(COALESCE(to_jsonb(bp) ->> 'gst_registration_type', '')),
         upper(COALESCE(bp.tax_mode, '')), trim(COALESCE(bp.gst_no, ''))
    INTO v_reg, v_mode, v_shop
    FROM public.business_profile bp WHERE bp.tenant_id = p_tenant_id
   ORDER BY bp.updated_at DESC NULLS LAST LIMIT 1;
  IF COALESCE(v_reg, '') NOT IN ('REGULAR', 'COMPOSITION', 'UNREGISTERED') THEN
    v_reg := CASE WHEN COALESCE(v_mode, '') = 'NONE' OR COALESCE(v_shop, '') = '' THEN 'UNREGISTERED' ELSE 'REGULAR' END;
  END IF;
  itc_eligible := COALESCE(p_itc_eligible, TRUE) AND v_reg = 'REGULAR' AND supplier_gstin IS NOT NULL;
END
