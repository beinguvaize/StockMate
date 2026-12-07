-- ==============================================================
-- Purchase GST, step 2 of 2: the bill total includes GST, and a
-- regular shop's stock cost does not move
-- ==============================================================
-- Exercises 20270162 and 20270163 after purchase_gst_before.sql ran the same
-- bills through production's 6 Dec 2026 functions (shop A).
--
--   1. Shop B, the new web / phone: every line sends its WITH-GST total and
--      p_prices_include_gst = false; edits send a deliberately wrong
--      unit_cost (the with-GST one). Every batch cost and costPrice after
--      every step equals shop A's: exactly on a new purchase, to the 4
--      places costPrice keeps on an edit (A's edit wrote the browser's
--      division, B's the server's, rounded like a new purchase). The
--      weighted average (P1 bought on two bills, then resized) equals A's.
--   2. Shop C, a cached copy of today's web on the new server: the same.
--   3. The supplier is owed the with-GST total (B) where A owed less.
--   4. Shops that cannot claim GST cost stock at what they pay, GST
--      included: tax_mode NONE, no GSTIN, COMPOSITION (20270162).
--   5. A regular shop's With GST bill costs the value before GST.
--   6. Round-off: within the line's total, never in its cost; at most 1.00
--      per line and per bill (process_purchase and edit_purchase_bill);
--      a line that does not add up is refused once the app says which
--      prices it typed; an older app is checked as before.
--   7. edit_purchase refuses to re-tax a new-style line for an older app.
--   8. Signatures, grants, the helpers closed to apps.
--
-- One DO block that always ends in RAISE EXCEPTION (ALL OK or the first
-- failure), so nothing it writes persists.

DO $test$
DECLARE
  sb public.pgst_shop; sc public.pgst_shop;
  r record;
  v_bill text;
  v_err text;
  t uuid; u text;
  pass int := 0;
BEGIN
  CREATE TEMP TABLE pgst_after (shop text, step text, line text, unit_cost numeric, p1_cost numeric, p2_cost numeric);

  CREATE FUNCTION pg_temp.snap(p_shop text, p_step text, p_lines text[]) RETURNS void LANGUAGE plpgsql AS $f$
  DECLARE r public.pgst_shop; l text;
  BEGIN
    SELECT * INTO r FROM public.pgst_shop WHERE shop = p_shop;
    FOREACH l IN ARRAY p_lines LOOP
      INSERT INTO pg_temp.pgst_after VALUES (p_shop, p_step, l,
        (SELECT unit_cost FROM public.product_batches WHERE purchase_id = p_shop || '-' || l),
        (SELECT "costPrice" FROM public.products WHERE id = r.p1),
        (SELECT "costPrice" FROM public.products WHERE id = r.p2));
    END LOOP;
  END $f$;

  -- One "Before GST" line. p_new: the new web / phone (with-GST total, the
  -- bill's choice sent); else today's web (the amount typed).
  CREATE FUNCTION pg_temp.buy(s public.pgst_shop, p_new boolean, p_line text, p_prod text, p_qty numeric,
    p_typed numeric, p_rate numeric, p_date text, p_billno text) RETURNS void LANGUAGE plpgsql AS $f$
  DECLARE v_half numeric := round(p_typed * p_rate / 100 / 2, 2);
  BEGIN
    PERFORM public.process_purchase(p_id := s.shop || '-' || p_line, p_product_id := p_prod, p_quantity := p_qty,
      p_total_amount := CASE WHEN p_new THEN p_typed + 2 * v_half ELSE p_typed END,
      p_supplier_id := s.supplier, p_payment_type := 'CREDIT', p_date := p_date, p_notes := NULL,
      p_user_id := s.usr, p_tenant_id := s.tenant, p_bill_no := p_billno,
      p_taxable_amount := p_typed, p_tax_rate := p_rate, p_cgst_amount := v_half, p_sgst_amount := v_half,
      p_igst_amount := 0, p_itc_eligible := true, p_supplier_gstin := '32AAKFM4821C1ZQ', p_place_of_supply := '32',
      p_prices_include_gst := CASE WHEN p_new THEN false END);
  END $f$;

  -- One edit_purchase_bill line, "Before GST".
  CREATE FUNCTION pg_temp.eline(s public.pgst_shop, p_new boolean, p_line text, p_prod text, p_qty numeric,
    p_typed numeric, p_rate numeric, p_unit_cost numeric) RETURNS jsonb LANGUAGE plpgsql AS $f$
  DECLARE v_half numeric := round(p_typed * p_rate / 100 / 2, 2);
  BEGIN
    RETURN jsonb_strip_nulls(jsonb_build_object('id', s.shop || '-' || p_line, 'product_id', p_prod, 'quantity', p_qty,
      'total_amount', CASE WHEN p_new THEN p_typed + 2 * v_half ELSE p_typed END, 'unit_cost', p_unit_cost,
      'taxable_amount', p_typed, 'tax_rate', p_rate, 'cgst_amount', v_half, 'sgst_amount', v_half, 'igst_amount', 0,
      'itc_eligible', true, 'supplier_gstin', '32AAKFM4821C1ZQ', 'place_of_supply', '32',
      'prices_include_gst', CASE WHEN p_new THEN false END));
  END $f$;

  CREATE FUNCTION pg_temp.run(p_shop text, p_new boolean) RETURNS void LANGUAGE plpgsql AS $f$
  DECLARE s public.pgst_shop; v_bill text;
  BEGIN
    SELECT * INTO s FROM public.pgst_shop WHERE shop = p_shop;
    PERFORM set_config('request.jwt.claim.sub', s.usr, true);
    PERFORM pg_temp.buy(s, p_new, 'L1', s.p1, 20, 9000, 5, '2026-12-01', 'MWT/1');
    PERFORM pg_temp.snap(p_shop, 's1', ARRAY['L1']);
    PERFORM pg_temp.buy(s, p_new, 'L2', s.p2, 18, 1708, 18, '2026-12-01', 'MWT/1');
    PERFORM pg_temp.snap(p_shop, 's2', ARRAY['L1', 'L2']);
    PERFORM pg_temp.buy(s, p_new, 'L3', s.p1, 24, 10920, 5, '2026-12-02', 'MWT/2');
    PERFORM pg_temp.snap(p_shop, 's3', ARRAY['L1', 'L2', 'L3']);
    SELECT bill_id INTO v_bill FROM public.purchases WHERE id = p_shop || '-L1';
    -- The new web sends the with-GST per-unit figure as unit_cost here, on
    -- purpose: the server must cost the line itself.
    PERFORM public.edit_purchase_bill(s.tenant, v_bill, s.supplier, 'CREDIT', '2026-12-01', 'MWT/1', jsonb_build_array(
      pg_temp.eline(s, p_new, 'L1', s.p1, 20, 8800, 5, CASE WHEN p_new THEN 462 ELSE 440 END),
      pg_temp.eline(s, p_new, 'L2', s.p2, 18, 1708, 18, CASE WHEN p_new THEN 111.968888888889 ELSE 94.88888888888889 END)),
      s.usr, NULL);
    PERFORM pg_temp.snap(p_shop, 's4', ARRAY['L1', 'L2', 'L3']);
    PERFORM public.edit_purchase_bill(s.tenant, v_bill, s.supplier, 'CREDIT', '2026-12-01', 'MWT/1', jsonb_build_array(
      pg_temp.eline(s, p_new, 'L1', s.p1, 25, 11000, 5, CASE WHEN p_new THEN 462 ELSE 440 END),
      pg_temp.eline(s, p_new, 'L2', s.p2, 18, 1708, 18, CASE WHEN p_new THEN 111.968888888889 ELSE 94.88888888888889 END)),
      s.usr, NULL);
    PERFORM pg_temp.snap(p_shop, 's5', ARRAY['L1', 'L2', 'L3']);
  END $f$;

  -- ── 1 and 2: cost identical before and after ──────────────────────────────
  PERFORM pg_temp.run('B', true);
  PERFORM pg_temp.run('C', false);
  IF (SELECT count(*) FROM public.pgst_before) <> 12 OR (SELECT count(*) FROM pg_temp.pgst_after) <> 24 THEN
    RAISE EXCEPTION 'FAIL setup: % before rows, % after rows', (SELECT count(*) FROM public.pgst_before), (SELECT count(*) FROM pg_temp.pgst_after);
  END IF;
  FOR r IN SELECT a.shop, b.step, b.line, b.unit_cost AS b_cost, a.unit_cost AS a_cost,
                  b.p1_cost AS b_p1, a.p1_cost AS a_p1, b.p2_cost AS b_p2, a.p2_cost AS a_p2
             FROM public.pgst_before b JOIN pg_temp.pgst_after a USING (step, line) LOOP
    -- New purchases (s1-s3): exactly the same. Edits (s4, s5): the same to
    -- the 4 places a cost is kept.
    IF (r.step IN ('s1', 's2', 's3') AND r.a_cost IS DISTINCT FROM r.b_cost)
       OR round(r.a_cost, 4) IS DISTINCT FROM round(r.b_cost, 4) THEN
      RAISE EXCEPTION 'FAIL cost % shop % line %: before %, after %', r.step, r.shop, r.line, r.b_cost, r.a_cost;
    END IF;
    IF r.a_p1 IS DISTINCT FROM r.b_p1 OR r.a_p2 IS DISTINCT FROM r.b_p2 THEN
      RAISE EXCEPTION 'FAIL costPrice % shop %: before P1 % P2 %, after P1 % P2 %', r.step, r.shop, r.b_p1, r.b_p2, r.a_p1, r.a_p2;
    END IF;
  END LOOP;
  -- The figures themselves, so a test that compares two wrong runs still fails.
  IF (SELECT p1_cost FROM public.pgst_before WHERE step = 's3' AND line = 'L1') <> round((20 * 450 + 24 * 455) / 44.0, 4)
     OR (SELECT unit_cost FROM public.pgst_before WHERE step = 's2' AND line = 'L2') <> 94.8889
     OR (SELECT p1_cost FROM public.pgst_before WHERE step = 's5' AND line = 'L1') <> round((25 * 440 + 24 * 455) / 49.0, 4)
     OR (SELECT unit_cost FROM pg_temp.pgst_after WHERE shop = 'B' AND step = 's4' AND line = 'L1') <> 440 THEN
    RAISE EXCEPTION 'FAIL the expected costs themselves';
  END IF;
  pass := pass + 1;

  -- ── 3: what is owed ───────────────────────────────────────────────────────
  SELECT * INTO sb FROM public.pgst_shop WHERE shop = 'B';
  SELECT * INTO sc FROM public.pgst_shop WHERE shop = 'C';
  IF (SELECT balance FROM public.suppliers WHERE id = sb.supplier) <> 9450 + 2015.44 + 11466
     OR (SELECT balance FROM public.suppliers WHERE id = 'SUP-A') <> 9000 + 1708 + 10920 THEN
    RAISE EXCEPTION 'FAIL owed: B % (want the with-GST totals), A %',
      (SELECT balance FROM public.suppliers WHERE id = sb.supplier), (SELECT balance FROM public.suppliers WHERE id = 'SUP-A');
  END IF;
  IF (SELECT total_amount FROM public.purchases WHERE id = 'B-L1') <> 11550
     OR (SELECT prices_include_gst FROM public.purchases WHERE id = 'B-L1') IS DISTINCT FROM false
     OR (SELECT prices_include_gst FROM public.purchases WHERE id = 'C-L1') IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL saved line: total %, basis B %, basis C %', (SELECT total_amount FROM public.purchases WHERE id = 'B-L1'),
      (SELECT prices_include_gst FROM public.purchases WHERE id = 'B-L1'), (SELECT prices_include_gst FROM public.purchases WHERE id = 'C-L1');
  END IF;
  pass := pass + 1;

  -- ── 4: shops that cannot claim GST cost what they pay ─────────────────────
  PERFORM set_config('request.jwt.claim.sub', sb.usr, true);
  FOR r IN SELECT * FROM (VALUES ('NONE', '32AAACK1234L1Z5', NULL), ('EXCLUSIVE', '', NULL),
                                 ('EXCLUSIVE', '32AAACK1234L1Z5', 'COMPOSITION')) AS x(mode, gstin, reg) LOOP
    UPDATE public.business_profile SET tax_mode = r.mode, gst_no = r.gstin, gst_registration_type = r.reg WHERE tenant_id = sb.tenant;
    -- no tax sent: the bill total as printed
    PERFORM public.process_purchase(p_id := 'B-N1-' || r.mode || r.gstin || COALESCE(r.reg, ''), p_product_id := sb.p2, p_quantity := 10,
      p_total_amount := 1180, p_supplier_id := sb.supplier, p_payment_type := 'CASH', p_date := '2026-12-03',
      p_notes := NULL, p_user_id := sb.usr, p_tenant_id := sb.tenant);
    -- tax sent anyway (an app that shows it): still what is paid
    PERFORM public.process_purchase(p_id := 'B-N2-' || r.mode || r.gstin || COALESCE(r.reg, ''), p_product_id := sb.p2, p_quantity := 10,
      p_total_amount := 1180, p_supplier_id := sb.supplier, p_payment_type := 'CASH', p_date := '2026-12-03',
      p_notes := NULL, p_user_id := sb.usr, p_tenant_id := sb.tenant, p_taxable_amount := 1000, p_tax_rate := 18,
      p_cgst_amount := 90, p_sgst_amount := 90, p_igst_amount := 0, p_prices_include_gst := true);
    IF (SELECT unit_cost FROM public.product_batches WHERE purchase_id = 'B-N1-' || r.mode || r.gstin || COALESCE(r.reg, '')) <> 118
       OR (SELECT unit_cost FROM public.product_batches WHERE purchase_id = 'B-N2-' || r.mode || r.gstin || COALESCE(r.reg, '')) <> 118 THEN
      RAISE EXCEPTION 'FAIL cannot-claim shop (%, GSTIN %, %) should cost 118.00', r.mode, r.gstin, r.reg;
    END IF;
  END LOOP;
  UPDATE public.business_profile SET tax_mode = 'EXCLUSIVE', gst_no = '32AAACK1234L1Z5', gst_registration_type = NULL WHERE tenant_id = sb.tenant;
  pass := pass + 1;

  -- ── 5: a regular shop's With GST bill costs the value before GST ─────────
  PERFORM public.process_purchase(p_id := 'B-W1', p_product_id := sb.p2, p_quantity := 24, p_total_amount := 6048,
    p_supplier_id := sb.supplier, p_payment_type := 'CREDIT', p_date := '2026-12-04', p_notes := NULL,
    p_user_id := sb.usr, p_tenant_id := sb.tenant, p_taxable_amount := 5760, p_tax_rate := 5,
    p_cgst_amount := 144, p_sgst_amount := 144, p_igst_amount := 0, p_prices_include_gst := true);
  IF (SELECT unit_cost FROM public.product_batches WHERE purchase_id = 'B-W1') <> 240 THEN
    RAISE EXCEPTION 'FAIL regular shop With GST line should cost 240.00, got %', (SELECT unit_cost FROM public.product_batches WHERE purchase_id = 'B-W1');
  END IF;
  pass := pass + 1;

  -- ── 6: round-off ──────────────────────────────────────────────────────────
  -- 1180.40 printed: 1000 + 180 GST + 0.40 round-off, on the line.
  PERFORM public.process_purchase(p_id := 'B-R1', p_product_id := sb.p2, p_quantity := 10, p_total_amount := 1180.40,
    p_supplier_id := sb.supplier, p_payment_type := 'CREDIT', p_date := '2026-12-05', p_notes := NULL,
    p_user_id := sb.usr, p_tenant_id := sb.tenant, p_taxable_amount := 1000, p_tax_rate := 18,
    p_cgst_amount := 90, p_sgst_amount := 90, p_igst_amount := 0, p_prices_include_gst := false, p_round_off := 0.40);
  IF (SELECT unit_cost FROM public.product_batches WHERE purchase_id = 'B-R1') <> 100
     OR (SELECT round_off FROM public.purchases WHERE id = 'B-R1') <> 0.40
     OR (SELECT total_amount FROM public.purchases WHERE id = 'B-R1') <> 1180.40 THEN
    RAISE EXCEPTION 'FAIL round-off line: cost %, round_off %', (SELECT unit_cost FROM public.product_batches WHERE purchase_id = 'B-R1'),
      (SELECT round_off FROM public.purchases WHERE id = 'B-R1');
  END IF;
  -- An unregistered shop: the round-off is not in the cost either.
  UPDATE public.business_profile SET tax_mode = 'NONE' WHERE tenant_id = sb.tenant;
  PERFORM public.process_purchase(p_id := 'B-R2', p_product_id := sb.p2, p_quantity := 10, p_total_amount := 999.60,
    p_supplier_id := sb.supplier, p_payment_type := 'CASH', p_date := '2026-12-05', p_notes := NULL,
    p_user_id := sb.usr, p_tenant_id := sb.tenant, p_round_off := -0.40);
  IF (SELECT unit_cost FROM public.product_batches WHERE purchase_id = 'B-R2') <> 100 THEN
    RAISE EXCEPTION 'FAIL unregistered round-off line should cost 100.00, got %', (SELECT unit_cost FROM public.product_batches WHERE purchase_id = 'B-R2');
  END IF;
  UPDATE public.business_profile SET tax_mode = 'EXCLUSIVE' WHERE tenant_id = sb.tenant;
  -- More than 1.00 on one line.
  BEGIN
    PERFORM public.process_purchase(p_id := 'B-R3', p_product_id := sb.p2, p_quantity := 1, p_total_amount := 101.5,
      p_supplier_id := sb.supplier, p_payment_type := 'CREDIT', p_date := '2026-12-06', p_notes := NULL,
      p_user_id := sb.usr, p_tenant_id := sb.tenant, p_round_off := 1.5);
    RAISE EXCEPTION 'FAIL a 1.50 round-off was accepted';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT LIKE 'PURCHASE_ROUND_OFF_TOO_BIG%' THEN RAISE; END IF;
  END;
  -- Two lines of one bill adding to more than 1.00 (0.40 already on B-R1).
  BEGIN
    PERFORM public.process_purchase(p_id := 'B-R4', p_product_id := sb.p1, p_quantity := 1, p_total_amount := 100.80,
      p_supplier_id := sb.supplier, p_payment_type := 'CREDIT', p_date := '2026-12-05', p_notes := NULL,
      p_user_id := sb.usr, p_tenant_id := sb.tenant, p_round_off := 0.80);
    RAISE EXCEPTION 'FAIL a bill with 1.20 of round-off was accepted';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT LIKE 'PURCHASE_ROUND_OFF_TOO_BIG%' THEN RAISE; END IF;
  END;
  IF (SELECT bill_id FROM public.purchases WHERE id = 'B-R1') IS NULL THEN RAISE EXCEPTION 'FAIL setup: B-R1 has no bill'; END IF;
  -- The column itself refuses it too, whoever writes.
  BEGIN
    UPDATE public.purchases SET round_off = 2 WHERE id = 'B-R1';
    RAISE EXCEPTION 'FAIL the column took a 2.00 round-off';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  -- A line that does not add up, from an app that says which prices it typed.
  BEGIN
    PERFORM public.process_purchase(p_id := 'B-M1', p_product_id := sb.p2, p_quantity := 10, p_total_amount := 1000,
      p_supplier_id := sb.supplier, p_payment_type := 'CREDIT', p_date := '2026-12-06', p_notes := NULL,
      p_user_id := sb.usr, p_tenant_id := sb.tenant, p_taxable_amount := 1000, p_tax_rate := 18,
      p_cgst_amount := 90, p_sgst_amount := 90, p_igst_amount := 0, p_prices_include_gst := false);
    RAISE EXCEPTION 'FAIL a before-GST total from a new app was accepted';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT LIKE 'PURCHASE_TOTAL_MISMATCH%' THEN RAISE; END IF;
  END;
  -- edit_purchase_bill: 0.80 more on another line of B-R1's bill.
  SELECT bill_id INTO v_bill FROM public.purchases WHERE id = 'B-W1';
  BEGIN
    PERFORM public.edit_purchase_bill(sb.tenant, v_bill, sb.supplier, 'CREDIT', '2026-12-04', NULL, jsonb_build_array(
      jsonb_build_object('id', 'B-W1', 'product_id', sb.p2, 'quantity', 24, 'total_amount', 6049.5, 'round_off', 1.5,
        'taxable_amount', 5760, 'tax_rate', 5, 'cgst_amount', 144, 'sgst_amount', 144, 'igst_amount', 0,
        'prices_include_gst', true)), sb.usr, NULL);
    RAISE EXCEPTION 'FAIL edit_purchase_bill took a 1.50 round-off';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT LIKE 'PURCHASE_ROUND_OFF_TOO_BIG%' THEN RAISE; END IF;
  END;
  PERFORM public.edit_purchase_bill(sb.tenant, v_bill, sb.supplier, 'CREDIT', '2026-12-04', NULL, jsonb_build_array(
    jsonb_build_object('id', 'B-W1', 'product_id', sb.p2, 'quantity', 24, 'total_amount', 6048.6, 'round_off', 0.6,
      'taxable_amount', 5760, 'tax_rate', 5, 'cgst_amount', 144, 'sgst_amount', 144, 'igst_amount', 0,
      'prices_include_gst', true)), sb.usr, NULL);
  IF (SELECT round_off FROM public.purchases WHERE id = 'B-W1') <> 0.6
     OR (SELECT unit_cost FROM public.product_batches WHERE purchase_id = 'B-W1') <> 240 THEN
    RAISE EXCEPTION 'FAIL edited round-off: %, cost %', (SELECT round_off FROM public.purchases WHERE id = 'B-W1'),
      (SELECT unit_cost FROM public.product_batches WHERE purchase_id = 'B-W1');
  END IF;
  -- Left out by an older app: the round-off stays.
  PERFORM public.edit_purchase_bill(sb.tenant, v_bill, sb.supplier, 'CREDIT', '2026-12-04', NULL, jsonb_build_array(
    jsonb_build_object('id', 'B-W1', 'product_id', sb.p2, 'quantity', 24, 'total_amount', 6048.6)), sb.usr, NULL);
  IF (SELECT round_off FROM public.purchases WHERE id = 'B-W1') <> 0.6 THEN
    RAISE EXCEPTION 'FAIL an edit that sent no round_off cleared it';
  END IF;
  pass := pass + 1;

  -- ── 7: an older app may not re-tax a new-style line ───────────────────────
  BEGIN
    PERFORM public.edit_purchase_bill(sb.tenant, v_bill, sb.supplier, 'CREDIT', '2026-12-04', NULL, jsonb_build_array(
      jsonb_build_object('id', 'B-W1', 'product_id', sb.p2, 'quantity', 24, 'total_amount', 6048.6, 'unit_cost', 252.025,
        'taxable_amount', 6048.6, 'tax_rate', 5, 'cgst_amount', 151.22, 'sgst_amount', 151.21, 'igst_amount', 0)), sb.usr, NULL);
    RAISE EXCEPTION 'FAIL an older app re-taxed a with-GST line';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT LIKE 'PURCHASE_EDIT_NEEDS_UPDATE%' THEN RAISE; END IF;
  END;
  -- ...but a line it saved itself (basis NULL) it still edits as before.
  SELECT bill_id INTO v_bill FROM public.purchases WHERE id = 'C-L1';
  PERFORM set_config('request.jwt.claim.sub', sc.usr, true);
  PERFORM public.edit_purchase_bill(sc.tenant, v_bill, sc.supplier, 'CREDIT', '2026-12-01', 'MWT/1', jsonb_build_array(
    pg_temp.eline(sc, false, 'L1', sc.p1, 25, 11000, 5, 440),
    pg_temp.eline(sc, false, 'L2', sc.p2, 18, 1708, 18, 94.88888888888889)), sc.usr, NULL);
  pass := pass + 1;

  -- ── 8: signatures and grants ──────────────────────────────────────────────
  IF (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname IN ('process_purchase', 'edit_purchase', 'edit_purchase_bill')) <> 3 THEN
    RAISE EXCEPTION 'FAIL more than one overload';
  END IF;
  IF NOT has_function_privilege('authenticated', 'public.process_purchase(text,text,numeric,numeric,text,text,text,text,text,uuid,uuid,text,numeric,numeric,numeric,numeric,numeric,numeric,boolean,text,text,numeric,boolean)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.process_purchase(text,text,numeric,numeric,text,text,text,text,text,uuid,uuid,text,numeric,numeric,numeric,numeric,numeric,numeric,boolean,text,text,numeric,boolean)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.purchase_line_stock_amount(uuid,numeric,numeric,boolean,numeric)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.shop_gst_registration(uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION 'FAIL grants';
  END IF;
  -- Another shop's id is refused (the shop check survived the rebuild).
  PERFORM set_config('request.jwt.claim.sub', sb.usr, true);
  BEGIN
    PERFORM public.process_purchase(p_id := 'X-1', p_product_id := sc.p1, p_quantity := 1, p_total_amount := 1,
      p_supplier_id := sc.supplier, p_payment_type := 'CASH', p_date := '2026-12-06', p_notes := NULL,
      p_user_id := sb.usr, p_tenant_id := sc.tenant);
    RAISE EXCEPTION 'FAIL another shop''s id was accepted';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM <> 'Access denied' THEN RAISE; END IF;
  END;
  pass := pass + 1;

  RAISE EXCEPTION 'ALL OK (% groups)', pass;
END
$test$;
