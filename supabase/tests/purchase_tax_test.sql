-- ==============================================================
-- Purchase tax test: a purchase line saves its GST, and nothing else moves
-- ==============================================================
-- Exercises 20261201_purchase_lines_save_their_tax.sql (+ 20261202 for case 7).
--
-- Cases
--   1. OLD CALL     the call an old app makes (no tax parameters) writes
--                   NULL tax fields, and the batch costs total / qty.
--   2. REGULAR      intra-state line with a registered supplier: the split
--                   is saved, ITC eligible, the supplier GSTIN taken from the
--                   supplier on file; the batch STILL costs total / qty.
--   3. INTER-STATE  IGST saved as sent.
--   4. NO GSTIN     a supplier with no GSTIN: tax saved, no ITC.
--   5. COMPOSITION  a composition shop: tax saved, no ITC, even if the
--                   caller says eligible.
--   6. REFUSED      incomplete tax, IGST with CGST, and tax that is not
--                   rate x taxable are refused.
--   7. EDIT         edit_purchase sending no tax keeps the saved tax, on the
--                   same amount or a new one (20261202).
--   8. ONE SIGNATURE exactly one process_purchase, not callable by anon.
--
-- Self-contained: a throwaway tenant inside BEGIN / ROLLBACK. Over MCP,
-- run the DO block alone: it ends with RAISE EXCEPTION 'ALL OK ...' so
-- nothing can commit.

BEGIN;

DO $test$
DECLARE
  k_tenant uuid;
  k_user   text := gen_random_uuid()::text;
  r record;
  v_cost numeric;
  v_err text;
BEGIN
  INSERT INTO public.tenants (name, slug)
  VALUES ('Purchase tax test', 'ptax-test-' || substr(md5(random()::text), 1, 8))
  RETURNING id INTO k_tenant;
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (k_user, 'Tax tester', k_tenant, ARRAY['OWNER']);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', k_user, 'role', 'authenticated')::text, true);

  INSERT INTO public.business_profile (id, tenant_id, name, gst_no, state, tax_mode)
  VALUES ('PT-BP', k_tenant, 'Tax shop', '32CCCCC2222C1Z7', 'Kerala', 'INCLUSIVE');
  INSERT INTO public.inventory_locations (tenant_id, name, type) VALUES (k_tenant, 'Main', 'WAREHOUSE');
  INSERT INTO public.suppliers (id, tenant_id, name, gstin) VALUES
    ('PT-S-KL', k_tenant, 'Kerala supplier', '32AAAAA0000A1Z5'),
    ('PT-S-TN', k_tenant, 'TN supplier', '33BBBBB1111B1Z6'),
    ('PT-S-NO', k_tenant, 'No GSTIN supplier', NULL);
  INSERT INTO public.products (id, tenant_id, name, "costPrice", stock, "taxRate")
  VALUES ('PT-P1', k_tenant, 'Taxed item', 0, 0, 18);

  -- 1. OLD CALL
  PERFORM public.process_purchase(p_id := 'PT-1', p_product_id := 'PT-P1', p_quantity := 10, p_total_amount := 1180,
    p_supplier_id := 'PT-S-KL', p_payment_type := 'CASH', p_date := CURRENT_DATE::text, p_notes := NULL,
    p_user_id := k_user, p_tenant_id := k_tenant, p_bill_no := 'B1', p_paid_amount := NULL);
  SELECT * INTO r FROM public.purchases WHERE id = 'PT-1';
  IF r.taxable_amount IS NOT NULL OR r.tax_rate IS NOT NULL OR r.cgst_amount IS NOT NULL OR r.itc_eligible IS NOT NULL
     OR r.supplier_gstin IS NOT NULL OR r.place_of_supply IS NOT NULL THEN
    RAISE EXCEPTION 'OLD CALL: tax fields should be NULL, got %', to_jsonb(r);
  END IF;
  SELECT unit_cost INTO v_cost FROM public.product_batches WHERE purchase_id = 'PT-1';
  IF v_cost <> 118 THEN RAISE EXCEPTION 'OLD CALL: batch cost % <> 118', v_cost; END IF;
  RAISE NOTICE 'OK: old call unchanged';

  -- 2. REGULAR intra-state
  PERFORM public.process_purchase(p_id := 'PT-2', p_product_id := 'PT-P1', p_quantity := 10, p_total_amount := 1180,
    p_supplier_id := 'PT-S-KL', p_payment_type := 'CASH', p_date := CURRENT_DATE::text, p_notes := NULL,
    p_user_id := k_user, p_tenant_id := k_tenant, p_bill_no := 'B2',
    p_taxable_amount := 1000, p_tax_rate := 18, p_cgst_amount := 90, p_sgst_amount := 90, p_igst_amount := 0,
    p_itc_eligible := true, p_place_of_supply := '32');
  SELECT * INTO r FROM public.purchases WHERE id = 'PT-2';
  IF r.taxable_amount <> 1000 OR r.tax_rate <> 18 OR r.cgst_amount <> 90 OR r.sgst_amount <> 90 OR r.igst_amount <> 0
     OR r.itc_eligible IS NOT TRUE OR r.supplier_gstin <> '32AAAAA0000A1Z5' OR r.place_of_supply <> '32' OR r.total_amount <> 1180 THEN
    RAISE EXCEPTION 'REGULAR: wrong row %', to_jsonb(r);
  END IF;
  SELECT unit_cost INTO v_cost FROM public.product_batches WHERE purchase_id = 'PT-2';
  IF v_cost <> 118 THEN RAISE EXCEPTION 'REGULAR: batch cost % <> 118 (cost must not change)', v_cost; END IF;
  RAISE NOTICE 'OK: regular line saved, cost unchanged';

  -- 3. INTER-STATE
  PERFORM public.process_purchase(p_id := 'PT-3', p_product_id := 'PT-P1', p_quantity := 1, p_total_amount := 1050,
    p_supplier_id := 'PT-S-TN', p_payment_type := 'CREDIT', p_date := CURRENT_DATE::text, p_notes := NULL,
    p_user_id := k_user, p_tenant_id := k_tenant,
    p_taxable_amount := 1000, p_tax_rate := 5, p_cgst_amount := 0, p_sgst_amount := 0, p_igst_amount := 50);
  SELECT * INTO r FROM public.purchases WHERE id = 'PT-3';
  IF r.igst_amount <> 50 OR r.cgst_amount <> 0 OR r.itc_eligible IS NOT TRUE OR r.supplier_gstin <> '33BBBBB1111B1Z6' THEN
    RAISE EXCEPTION 'INTER-STATE: wrong row %', to_jsonb(r);
  END IF;
  RAISE NOTICE 'OK: inter-state IGST';

  -- 4. NO GSTIN
  PERFORM public.process_purchase(p_id := 'PT-4', p_product_id := 'PT-P1', p_quantity := 1, p_total_amount := 118,
    p_supplier_id := 'PT-S-NO', p_payment_type := 'CASH', p_date := CURRENT_DATE::text, p_notes := NULL,
    p_user_id := k_user, p_tenant_id := k_tenant,
    p_taxable_amount := 100, p_tax_rate := 18, p_cgst_amount := 9, p_sgst_amount := 9, p_igst_amount := 0, p_itc_eligible := true);
  SELECT * INTO r FROM public.purchases WHERE id = 'PT-4';
  IF r.itc_eligible IS NOT FALSE OR r.supplier_gstin IS NOT NULL OR r.cgst_amount <> 9 THEN
    RAISE EXCEPTION 'NO GSTIN: wrong row %', to_jsonb(r);
  END IF;
  RAISE NOTICE 'OK: no-GSTIN supplier gets no ITC';

  -- 5. COMPOSITION
  UPDATE public.business_profile SET gst_registration_type = 'COMPOSITION' WHERE tenant_id = k_tenant;
  PERFORM public.process_purchase(p_id := 'PT-5', p_product_id := 'PT-P1', p_quantity := 1, p_total_amount := 118,
    p_supplier_id := 'PT-S-KL', p_payment_type := 'CASH', p_date := CURRENT_DATE::text, p_notes := NULL,
    p_user_id := k_user, p_tenant_id := k_tenant,
    p_taxable_amount := 100, p_tax_rate := 18, p_cgst_amount := 9, p_sgst_amount := 9, p_igst_amount := 0, p_itc_eligible := true);
  SELECT * INTO r FROM public.purchases WHERE id = 'PT-5';
  IF r.itc_eligible IS NOT FALSE THEN RAISE EXCEPTION 'COMPOSITION: ITC should be false, got %', to_jsonb(r); END IF;
  UPDATE public.business_profile SET gst_registration_type = NULL WHERE tenant_id = k_tenant;
  RAISE NOTICE 'OK: composition shop gets no ITC';

  -- 6. REFUSED
  BEGIN
    PERFORM public.process_purchase(p_id := 'PT-6a', p_product_id := 'PT-P1', p_quantity := 1, p_total_amount := 118,
      p_supplier_id := 'PT-S-KL', p_payment_type := 'CASH', p_date := CURRENT_DATE::text, p_notes := NULL,
      p_user_id := k_user, p_tenant_id := k_tenant, p_tax_rate := 18);
    RAISE EXCEPTION 'REFUSED: incomplete tax was accepted';
  EXCEPTION WHEN raise_exception THEN
    GET STACKED DIAGNOSTICS v_err = MESSAGE_TEXT;
    IF v_err NOT LIKE 'PURCHASE_TAX_INCOMPLETE%' THEN RAISE EXCEPTION 'REFUSED (incomplete): %', v_err; END IF;
  END;
  BEGIN
    PERFORM public.process_purchase(p_id := 'PT-6b', p_product_id := 'PT-P1', p_quantity := 1, p_total_amount := 118,
      p_supplier_id := 'PT-S-KL', p_payment_type := 'CASH', p_date := CURRENT_DATE::text, p_notes := NULL,
      p_user_id := k_user, p_tenant_id := k_tenant,
      p_taxable_amount := 100, p_tax_rate := 18, p_cgst_amount := 9, p_sgst_amount := 0, p_igst_amount := 9);
    RAISE EXCEPTION 'REFUSED: IGST with CGST was accepted';
  EXCEPTION WHEN raise_exception THEN
    GET STACKED DIAGNOSTICS v_err = MESSAGE_TEXT;
    IF v_err NOT LIKE 'PURCHASE_TAX_INVALID%' THEN RAISE EXCEPTION 'REFUSED (both): %', v_err; END IF;
  END;
  BEGIN
    PERFORM public.process_purchase(p_id := 'PT-6c', p_product_id := 'PT-P1', p_quantity := 1, p_total_amount := 118,
      p_supplier_id := 'PT-S-KL', p_payment_type := 'CASH', p_date := CURRENT_DATE::text, p_notes := NULL,
      p_user_id := k_user, p_tenant_id := k_tenant,
      p_taxable_amount := 100, p_tax_rate := 18, p_cgst_amount := 5, p_sgst_amount := 5, p_igst_amount := 0);
    RAISE EXCEPTION 'REFUSED: wrong tax was accepted';
  EXCEPTION WHEN raise_exception THEN
    GET STACKED DIAGNOSTICS v_err = MESSAGE_TEXT;
    IF v_err NOT LIKE 'PURCHASE_TAX_MISMATCH%' THEN RAISE EXCEPTION 'REFUSED (mismatch): %', v_err; END IF;
  END;
  IF EXISTS (SELECT 1 FROM public.purchases WHERE id LIKE 'PT-6%') THEN
    RAISE EXCEPTION 'REFUSED: a refused line was written';
  END IF;
  RAISE NOTICE 'OK: bad tax refused, nothing written';

  -- 7. EDIT
  PERFORM public.edit_purchase('PT-2', k_tenant, 'PT-P1', 'PT-S-KL', 10, 1180, NULL, 'CASH', CURRENT_DATE::text, 'note only', k_user, NULL);
  SELECT * INTO r FROM public.purchases WHERE id = 'PT-2';
  IF r.tax_rate IS DISTINCT FROM 18 OR r.cgst_amount IS DISTINCT FROM 90 OR r.itc_eligible IS NOT TRUE THEN
    RAISE EXCEPTION 'EDIT: same amount should keep the tax, got %', to_jsonb(r);
  END IF;
  PERFORM public.edit_purchase('PT-2', k_tenant, 'PT-P1', 'PT-S-KL', 10, 1300, NULL, 'CASH', CURRENT_DATE::text, 'new amount', k_user, NULL);
  SELECT * INTO r FROM public.purchases WHERE id = 'PT-2';
  -- An edit that sends no tax leaves the saved tax alone (20261202).
  IF r.tax_rate IS DISTINCT FROM 18 OR r.cgst_amount IS DISTINCT FROM 90 OR r.itc_eligible IS NOT TRUE OR r.total_amount <> 1300 THEN
    RAISE EXCEPTION 'EDIT: an edit with no tax should leave the saved tax, got %', to_jsonb(r);
  END IF;
  RAISE NOTICE 'OK: edit without tax keeps the saved tax';

  -- 8. ONE SIGNATURE
  IF (SELECT count(*) FROM pg_proc WHERE proname = 'process_purchase' AND pronamespace = 'public'::regnamespace) <> 1 THEN
    RAISE EXCEPTION 'ONE SIGNATURE: overloads exist';
  END IF;
  IF has_function_privilege('anon', 'public.process_purchase(text,text,numeric,numeric,text,text,text,text,text,uuid,uuid,text,numeric,numeric,numeric,numeric,numeric,numeric,boolean,text,text)', 'EXECUTE') THEN
    RAISE EXCEPTION 'ONE SIGNATURE: anon can execute';
  END IF;
  RAISE NOTICE 'OK: one signature, anon refused';
END $test$;

ROLLBACK;
