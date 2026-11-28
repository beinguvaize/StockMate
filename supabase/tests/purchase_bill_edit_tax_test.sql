-- ==============================================================
-- Purchase bill edit keeps its tax (20261202)
-- ==============================================================
-- Cases
--   1. RE-SAVE   edit a taxed two-line bill through edit_purchase_bill with
--                each line's tax sent: the new tax is saved and still adds up
--                (heads = taxable x rate, taxable + tax = line amount).
--   2. OLD APP   edit again with no tax keys (an older client), changing an
--                amount: the saved tax is left exactly as it was, not blanked.
--   3. REFUSED   an edit with tax that does not add up is refused and the
--                whole bill is unchanged.
--   4. COST      the batch cost still follows total / quantity.
--   5. GRANTS    one signature each; anon cannot edit; the verdict helper is
--                not callable by authenticated.
--
-- Self-contained: a throwaway tenant inside BEGIN / ROLLBACK. Over MCP, run
-- the DO block alone with a closing RAISE so nothing can commit.

BEGIN;

DO $test$
DECLARE
  k_tenant uuid;
  k_user   text := gen_random_uuid()::text;
  r record;
  v_cost numeric;
  v_err text;
  v_before jsonb;
BEGIN
  INSERT INTO public.tenants (name, slug)
  VALUES ('Bill edit tax test', 'pbet-' || substr(md5(random()::text), 1, 8))
  RETURNING id INTO k_tenant;
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (k_user, 'Edit tester', k_tenant, ARRAY['OWNER']);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', k_user, 'role', 'authenticated')::text, true);
  INSERT INTO public.business_profile (id, tenant_id, name, gst_no, state, tax_mode)
  VALUES ('PBE-BP', k_tenant, 'Tax shop', '32CCCCC2222C1Z7', 'Kerala', 'INCLUSIVE');
  INSERT INTO public.inventory_locations (tenant_id, name, type) VALUES (k_tenant, 'Main', 'WAREHOUSE');
  INSERT INTO public.suppliers (id, tenant_id, name, gstin) VALUES ('PBE-S', k_tenant, 'Kerala supplier', '32AAAAA0000A1Z5');
  INSERT INTO public.products (id, tenant_id, name, "costPrice", stock, "taxRate") VALUES
    ('PBE-P1', k_tenant, 'Item one', 0, 0, 18), ('PBE-P2', k_tenant, 'Item two', 0, 0, 5);

  PERFORM public.process_purchase(p_id := 'PBE-1', p_product_id := 'PBE-P1', p_quantity := 10, p_total_amount := 1180,
    p_supplier_id := 'PBE-S', p_payment_type := 'CASH', p_date := CURRENT_DATE::text, p_notes := NULL,
    p_user_id := k_user, p_tenant_id := k_tenant, p_bill_no := 'EB1',
    p_taxable_amount := 1000, p_tax_rate := 18, p_cgst_amount := 90, p_sgst_amount := 90, p_igst_amount := 0, p_place_of_supply := '32');
  PERFORM public.process_purchase(p_id := 'PBE-2', p_product_id := 'PBE-P2', p_quantity := 4, p_total_amount := 420,
    p_supplier_id := 'PBE-S', p_payment_type := 'CASH', p_date := CURRENT_DATE::text, p_notes := NULL,
    p_user_id := k_user, p_tenant_id := k_tenant, p_bill_no := 'EB1',
    p_taxable_amount := 400, p_tax_rate := 5, p_cgst_amount := 10, p_sgst_amount := 10, p_igst_amount := 0, p_place_of_supply := '32');
  -- One bill, whatever the shop's bill_id trigger did.
  UPDATE public.purchases SET bill_id = 'PBE-BILL' WHERE id IN ('PBE-1', 'PBE-2');

  -- 1. RE-SAVE: line 1 goes to 2360 (2000 + 180 + 180), line 2 unchanged, both send tax.
  PERFORM public.edit_purchase_bill(k_tenant, 'PBE-BILL', 'PBE-S', 'CASH', CURRENT_DATE::text, 'EB1', jsonb_build_array(
    jsonb_build_object('id', 'PBE-1', 'product_id', 'PBE-P1', 'quantity', 20, 'total_amount', 2360, 'unit_cost', 118,
      'taxable_amount', 2000, 'tax_rate', 18, 'cgst_amount', 180, 'sgst_amount', 180, 'igst_amount', 0,
      'itc_eligible', true, 'supplier_gstin', '32AAAAA0000A1Z5', 'place_of_supply', '32'),
    jsonb_build_object('id', 'PBE-2', 'product_id', 'PBE-P2', 'quantity', 4, 'total_amount', 420, 'unit_cost', 105,
      'taxable_amount', 400, 'tax_rate', 5, 'cgst_amount', 10, 'sgst_amount', 10, 'igst_amount', 0, 'itc_eligible', true)
  ), k_user, NULL);
  SELECT * INTO r FROM public.purchases WHERE id = 'PBE-1';
  IF r.taxable_amount <> 2000 OR r.tax_rate <> 18 OR r.cgst_amount <> 180 OR r.sgst_amount <> 180 OR r.itc_eligible IS NOT TRUE
     OR r.total_amount <> 2360 OR r.supplier_gstin <> '32AAAAA0000A1Z5' THEN
    RAISE EXCEPTION 'RE-SAVE: line 1 wrong %', to_jsonb(r);
  END IF;
  IF abs(r.cgst_amount + r.sgst_amount - round(r.taxable_amount * r.tax_rate / 100, 2)) > 0.05
     OR abs(r.taxable_amount + r.cgst_amount + r.sgst_amount + r.igst_amount - r.total_amount) > 0.05 THEN
    RAISE EXCEPTION 'RE-SAVE: line 1 does not add up %', to_jsonb(r);
  END IF;
  SELECT * INTO r FROM public.purchases WHERE id = 'PBE-2';
  IF r.tax_rate <> 5 OR r.cgst_amount <> 10 OR r.taxable_amount <> 400 THEN
    RAISE EXCEPTION 'RE-SAVE: line 2 wrong %', to_jsonb(r);
  END IF;

  -- 4. COST follows total / quantity.
  SELECT unit_cost INTO v_cost FROM public.product_batches WHERE purchase_id = 'PBE-1';
  IF v_cost <> 118 THEN RAISE EXCEPTION 'COST: batch cost % <> 118', v_cost; END IF;

  -- 2. OLD APP: no tax keys, line 2's amount changes; saved tax stays.
  PERFORM public.edit_purchase_bill(k_tenant, 'PBE-BILL', 'PBE-S', 'CASH', CURRENT_DATE::text, 'EB1', jsonb_build_array(
    jsonb_build_object('id', 'PBE-1', 'product_id', 'PBE-P1', 'quantity', 20, 'total_amount', 2360, 'unit_cost', 118, 'notes', 'old app'),
    jsonb_build_object('id', 'PBE-2', 'product_id', 'PBE-P2', 'quantity', 4, 'total_amount', 440, 'unit_cost', 110)
  ), k_user, NULL);
  SELECT * INTO r FROM public.purchases WHERE id = 'PBE-1';
  IF r.taxable_amount IS DISTINCT FROM 2000 OR r.cgst_amount IS DISTINCT FROM 180 OR r.itc_eligible IS NOT TRUE OR r.notes <> 'old app' THEN
    RAISE EXCEPTION 'OLD APP: line 1 tax was touched %', to_jsonb(r);
  END IF;
  SELECT * INTO r FROM public.purchases WHERE id = 'PBE-2';
  IF r.total_amount <> 440 OR r.tax_rate IS DISTINCT FROM 5 OR r.taxable_amount IS DISTINCT FROM 400
     OR r.cgst_amount IS DISTINCT FROM 10 OR r.sgst_amount IS DISTINCT FROM 10 OR r.supplier_gstin IS DISTINCT FROM '32AAAAA0000A1Z5' THEN
    RAISE EXCEPTION 'OLD APP: line 2 tax was blanked or changed %', to_jsonb(r);
  END IF;

  -- 3. REFUSED: tax that does not add up; nothing in the bill moves.
  SELECT jsonb_agg(to_jsonb(p) - 'updated_at' ORDER BY id) INTO v_before FROM public.purchases p WHERE bill_id = 'PBE-BILL';
  BEGIN
    PERFORM public.edit_purchase_bill(k_tenant, 'PBE-BILL', 'PBE-S', 'CASH', CURRENT_DATE::text, 'EB1', jsonb_build_array(
      jsonb_build_object('id', 'PBE-1', 'product_id', 'PBE-P1', 'quantity', 20, 'total_amount', 9999, 'unit_cost', 1),
      jsonb_build_object('id', 'PBE-2', 'product_id', 'PBE-P2', 'quantity', 4, 'total_amount', 440,
        'taxable_amount', 400, 'tax_rate', 5, 'cgst_amount', 50, 'sgst_amount', 50, 'igst_amount', 0)
    ), k_user, NULL);
    RAISE EXCEPTION 'REFUSED: bad tax was accepted';
  EXCEPTION WHEN raise_exception THEN
    GET STACKED DIAGNOSTICS v_err = MESSAGE_TEXT;
    IF v_err NOT LIKE 'PURCHASE_TAX_MISMATCH%' THEN RAISE EXCEPTION 'REFUSED: %', v_err; END IF;
  END;
  IF (SELECT jsonb_agg(to_jsonb(p) - 'updated_at' ORDER BY id) FROM public.purchases p WHERE bill_id = 'PBE-BILL') <> v_before THEN
    RAISE EXCEPTION 'REFUSED: the bill changed';
  END IF;

  -- 5. GRANTS
  IF (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace
        AND proname IN ('edit_purchase', 'edit_purchase_bill', 'process_purchase')) <> 3 THEN
    RAISE EXCEPTION 'GRANTS: overloads exist';
  END IF;
  IF has_function_privilege('anon', 'public.edit_purchase(text,uuid,text,text,numeric,numeric,numeric,text,text,text,text,text,numeric,numeric,numeric,numeric,numeric,boolean,text,text)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.edit_purchase_bill(uuid,text,text,text,text,text,jsonb,text,text)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.purchase_line_tax_verdict(uuid,text,numeric,numeric,numeric,numeric,numeric,numeric,boolean,text)', 'EXECUTE') THEN
    RAISE EXCEPTION 'GRANTS: too wide';
  END IF;
  IF NOT has_function_privilege('authenticated', 'public.edit_purchase_bill(uuid,text,text,text,text,text,jsonb,text,text)', 'EXECUTE') THEN
    RAISE EXCEPTION 'GRANTS: authenticated cannot edit a bill';
  END IF;
  RAISE NOTICE 'OK: bill edit keeps and re-saves tax';
END $test$;

ROLLBACK;
