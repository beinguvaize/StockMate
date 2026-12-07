-- ==============================================================
-- Purchase GST, step 1 of 2: stock cost through TODAY's functions
-- ==============================================================
-- Run by purchase_gst_local.sh BEFORE 20270162/20270163, on production's
-- 6 Dec 2026 bodies. Kept (committed) so purchase_gst_cost_test.sql can
-- compare the new functions against it.
--
-- Three shops on regular GST, set up identically (Kerala, tax_mode
-- EXCLUSIVE, a GSTIN; a Kerala supplier with a GSTIN; products P1, P2):
--   A  used here, by today's web through today's functions
--   B  used after the migration, by the new web / phone
--   C  used after the migration, by a cached copy of today's web
--
-- Shop A, the way today's web sends a "Before GST" line (shop tax_mode
-- EXCLUSIVE): p_total_amount = the amount typed (before GST), taxable = the
-- same, the GST on top saved but not owed. Edits come through
-- edit_purchase_bill with unit_cost = total / quantity as the browser divides.
--   s1  bill 1, line L1: P1, 20 bags at 450.00 = 9,000.00, 5%
--   s2  bill 1, line L2: P2, 18 pcs, 1,708.00, 18%       (1708/18 does not divide)
--   s3  bill 2 (next day), line L3: P1, 24 at 455.00 = 10,920.00, 5%
--   s4  edit bill 1: L1 to 8,800.00 (440.00 each); L2 unchanged
--   s5  edit bill 1: L1 to 25 bags, 11,000.00
-- After each step: every line's batch cost and both products' costPrice.

CREATE TABLE public.pgst_shop (shop text PRIMARY KEY, tenant uuid, usr text, supplier text, p1 text, p2 text);
CREATE TABLE public.pgst_before (step text, line text, unit_cost numeric, p1_cost numeric, p2_cost numeric,
  PRIMARY KEY (step, line));

DO $setup$
DECLARE s text; t uuid; u text;
BEGIN
  FOREACH s IN ARRAY ARRAY['A', 'B', 'C'] LOOP
    t := gen_random_uuid(); u := gen_random_uuid()::text;
    INSERT INTO public.users VALUES (u, t, ARRAY['OWNER']);
    INSERT INTO public.business_profile (id, tenant_id, tax_mode, gst_no) VALUES ('BP-' || s, t, 'EXCLUSIVE', '32AAACK1234L1Z5');
    INSERT INTO public.suppliers (id, tenant_id, name, gstin) VALUES ('SUP-' || s, t, 'Supplier ' || s, '32AAKFM4821C1ZQ');
    INSERT INTO public.inventory_locations (tenant_id, type) VALUES (t, 'WAREHOUSE');
    INSERT INTO public.products (id, tenant_id) VALUES ('P1-' || s, t), ('P2-' || s, t);
    INSERT INTO public.pgst_shop VALUES (s, t, u, 'SUP-' || s, 'P1-' || s, 'P2-' || s);
  END LOOP;
END
$setup$;

CREATE FUNCTION pg_temp.snap(p_shop text, p_step text, p_lines text[]) RETURNS void LANGUAGE plpgsql AS $f$
DECLARE r public.pgst_shop; l text;
BEGIN
  SELECT * INTO r FROM public.pgst_shop WHERE shop = p_shop;
  FOREACH l IN ARRAY p_lines LOOP
    INSERT INTO public.pgst_before VALUES (p_step, l,
      (SELECT unit_cost FROM public.product_batches WHERE purchase_id = p_shop || '-' || l),
      (SELECT "costPrice" FROM public.products WHERE id = r.p1),
      (SELECT "costPrice" FROM public.products WHERE id = r.p2));
  END LOOP;
END $f$;

DO $before$
DECLARE r public.pgst_shop; v_bill text;
BEGIN
  SELECT * INTO r FROM public.pgst_shop WHERE shop = 'A';
  PERFORM set_config('request.jwt.claim.sub', r.usr, true);

  PERFORM public.process_purchase(p_id := 'A-L1', p_product_id := r.p1, p_quantity := 20, p_total_amount := 9000,
    p_supplier_id := r.supplier, p_payment_type := 'CREDIT', p_date := '2026-12-01', p_notes := NULL,
    p_user_id := r.usr, p_tenant_id := r.tenant, p_bill_no := 'MWT/1',
    p_taxable_amount := 9000, p_tax_rate := 5, p_cgst_amount := 225, p_sgst_amount := 225, p_igst_amount := 0,
    p_itc_eligible := true, p_supplier_gstin := '32AAKFM4821C1ZQ', p_place_of_supply := '32');
  PERFORM pg_temp.snap('A', 's1', ARRAY['L1']);

  PERFORM public.process_purchase(p_id := 'A-L2', p_product_id := r.p2, p_quantity := 18, p_total_amount := 1708,
    p_supplier_id := r.supplier, p_payment_type := 'CREDIT', p_date := '2026-12-01', p_notes := NULL,
    p_user_id := r.usr, p_tenant_id := r.tenant, p_bill_no := 'MWT/1',
    p_taxable_amount := 1708, p_tax_rate := 18, p_cgst_amount := 153.72, p_sgst_amount := 153.72, p_igst_amount := 0,
    p_itc_eligible := true, p_supplier_gstin := '32AAKFM4821C1ZQ', p_place_of_supply := '32');
  PERFORM pg_temp.snap('A', 's2', ARRAY['L1', 'L2']);

  PERFORM public.process_purchase(p_id := 'A-L3', p_product_id := r.p1, p_quantity := 24, p_total_amount := 10920,
    p_supplier_id := r.supplier, p_payment_type := 'CREDIT', p_date := '2026-12-02', p_notes := NULL,
    p_user_id := r.usr, p_tenant_id := r.tenant, p_bill_no := 'MWT/2',
    p_taxable_amount := 10920, p_tax_rate := 5, p_cgst_amount := 273, p_sgst_amount := 273, p_igst_amount := 0,
    p_itc_eligible := true, p_supplier_gstin := '32AAKFM4821C1ZQ', p_place_of_supply := '32');
  PERFORM pg_temp.snap('A', 's3', ARRAY['L1', 'L2', 'L3']);

  SELECT bill_id INTO v_bill FROM public.purchases WHERE id = 'A-L1';
  IF v_bill IS DISTINCT FROM (SELECT bill_id FROM public.purchases WHERE id = 'A-L2') THEN
    RAISE EXCEPTION 'setup: L1 and L2 should be one bill';
  END IF;

  PERFORM public.edit_purchase_bill(r.tenant, v_bill, r.supplier, 'CREDIT', '2026-12-01', 'MWT/1', jsonb_build_array(
    jsonb_build_object('id', 'A-L1', 'product_id', r.p1, 'quantity', 20, 'total_amount', 8800, 'unit_cost', 440,
      'taxable_amount', 8800, 'tax_rate', 5, 'cgst_amount', 220, 'sgst_amount', 220, 'igst_amount', 0,
      'itc_eligible', true, 'supplier_gstin', '32AAKFM4821C1ZQ', 'place_of_supply', '32'),
    -- 1708 / 18 as a browser divides it.
    jsonb_build_object('id', 'A-L2', 'product_id', r.p2, 'quantity', 18, 'total_amount', 1708, 'unit_cost', 94.88888888888889,
      'taxable_amount', 1708, 'tax_rate', 18, 'cgst_amount', 153.72, 'sgst_amount', 153.72, 'igst_amount', 0,
      'itc_eligible', true, 'supplier_gstin', '32AAKFM4821C1ZQ', 'place_of_supply', '32')), r.usr, NULL);
  PERFORM pg_temp.snap('A', 's4', ARRAY['L1', 'L2', 'L3']);

  PERFORM public.edit_purchase_bill(r.tenant, v_bill, r.supplier, 'CREDIT', '2026-12-01', 'MWT/1', jsonb_build_array(
    jsonb_build_object('id', 'A-L1', 'product_id', r.p1, 'quantity', 25, 'total_amount', 11000, 'unit_cost', 440,
      'taxable_amount', 11000, 'tax_rate', 5, 'cgst_amount', 275, 'sgst_amount', 275, 'igst_amount', 0,
      'itc_eligible', true, 'supplier_gstin', '32AAKFM4821C1ZQ', 'place_of_supply', '32'),
    jsonb_build_object('id', 'A-L2', 'product_id', r.p2, 'quantity', 18, 'total_amount', 1708, 'unit_cost', 94.88888888888889,
      'taxable_amount', 1708, 'tax_rate', 18, 'cgst_amount', 153.72, 'sgst_amount', 153.72, 'igst_amount', 0,
      'itc_eligible', true, 'supplier_gstin', '32AAKFM4821C1ZQ', 'place_of_supply', '32')), r.usr, NULL);
  PERFORM pg_temp.snap('A', 's5', ARRAY['L1', 'L2', 'L3']);
END
$before$;
