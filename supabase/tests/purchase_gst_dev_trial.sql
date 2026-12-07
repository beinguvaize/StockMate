-- ==============================================================
-- Purchase GST: trial on the DEV project after 20270162-20270165
-- ==============================================================
-- Two fresh shops (a REGULAR one and a COMPOSITION one), fresh ids every run,
-- every write through the RPCs the apps call. Each case runs in its own
-- sub-block and logs PASS/FAIL with its figures; the whole block ends in
-- RAISE EXCEPTION with the log, so nothing it wrote is kept.
--
-- DEV ONLY. Never run against production.

DO $trial$
DECLARE
  px text := 'TR' || to_char(clock_timestamp(), 'MMDDHH24MISSMS');
  tr uuid := gen_random_uuid();  ur text := gen_random_uuid()::text;
  tc uuid := gen_random_uuid();  uc text := gen_random_uuid()::text;
  sg text; sn text; p1 text; p2 text; csg text; cp1 text;
  out text := '';
  b0 numeric; b1 numeric; v_bill text; j jsonb;
  ok boolean;
BEGIN
  sg := px || '-SG'; sn := px || '-SN'; p1 := px || '-P1'; p2 := px || '-P2';
  csg := px || '-CSG'; cp1 := px || '-CP1';

  -- ── helpers ──────────────────────────────────────────────────────────────
  CREATE FUNCTION pg_temp.gla(p_id text, p_code text) RETURNS numeric LANGUAGE sql AS $f$
    SELECT COALESCE(sum(COALESCE(l.debit, 0) - COALESCE(l.credit, 0)), 0)
      FROM public.gl_journals g JOIN public.gl_lines l ON l.journal_id = g.id
      JOIN public.gl_accounts a ON a.id = l.account_id
     WHERE g.reference_type = 'PURCHASE' AND g.reference_id = p_id AND a.code = p_code $f$;
  CREATE FUNCTION pg_temp.glsum(p_id text) RETURNS text LANGUAGE sql AS $f$
    SELECT COALESCE(string_agg(a.code || '=' || (sum_d)::text, ' ' ORDER BY a.code), 'no journal')
      FROM (SELECT l.account_id, sum(COALESCE(l.debit, 0) - COALESCE(l.credit, 0)) AS sum_d
              FROM public.gl_journals g JOIN public.gl_lines l ON l.journal_id = g.id
             WHERE g.reference_type = 'PURCHASE' AND g.reference_id = p_id GROUP BY l.account_id) s
      JOIN public.gl_accounts a ON a.id = s.account_id $f$;
  CREATE FUNCTION pg_temp.cost(p_id text) RETURNS numeric LANGUAGE sql AS $f$
    SELECT unit_cost FROM public.product_batches WHERE purchase_id = p_id LIMIT 1 $f$;
  CREATE FUNCTION pg_temp.bal(p_sup text) RETURNS numeric LANGUAGE sql AS $f$
    SELECT COALESCE(balance, 0) FROM public.suppliers WHERE id = p_sup $f$;
  CREATE FUNCTION pg_temp.line(p_id text) RETURNS text LANGUAGE sql AS $f$
    SELECT format('total %s taxable %s gst %s itc %s basis %s round %s', total_amount, taxable_amount,
                  COALESCE(cgst_amount, 0) + COALESCE(sgst_amount, 0) + COALESCE(igst_amount, 0),
                  itc_eligible, prices_include_gst, round_off)
      FROM public.purchases WHERE id = p_id $f$;

  -- ── setup ────────────────────────────────────────────────────────────────
  INSERT INTO public.tenants (id, name, slug) VALUES (tr, 'Trial regular', lower(px) || '-r'), (tc, 'Trial composition', lower(px) || '-c');
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (ur, 'Owner R', tr, ARRAY['OWNER']), (uc, 'Owner C', tc, ARRAY['OWNER']);
  INSERT INTO public.business_profile (id, tenant_id, name, state, tax_mode, timezone, gst_no, gst_registration_type) VALUES
    (px || '-BPR', tr, 'Trial regular', 'Kerala', 'EXCLUSIVE', 'Asia/Kolkata', '32AAACK1234L1Z5', 'REGULAR'),
    (px || '-BPC', tc, 'Trial composition', 'Kerala', 'EXCLUSIVE', 'Asia/Kolkata', '32AAACK5678L1Z5', 'COMPOSITION');
  INSERT INTO public.suppliers (id, tenant_id, name, gstin) VALUES
    (sg, tr, 'Supplier with GSTIN', '32AAKFM4821C1ZQ'), (sn, tr, 'Supplier no GSTIN', NULL),
    (csg, tc, 'Supplier with GSTIN', '32AAKFM4821C1ZQ');
  INSERT INTO public.products (id, tenant_id, name) VALUES (p1, tr, 'Trial P1'), (p2, tr, 'Trial P2'), (cp1, tc, 'Trial CP1');
  -- No Cash account up front: DEV now has accounts_pkey (as production does),
  -- so ledger_account_provision creates one on the first cash purchase.
  out := out || format(E'\nsetup prefix %s; new shops have 1250: R %s C %s',
    px, public.gl_account_id(tr, '1250') IS NOT NULL, public.gl_account_id(tc, '1250') IS NOT NULL);

  PERFORM set_config('request.jwt.claim.sub', ur, true);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', ur, 'role', 'authenticated')::text, true);

  -- ── R1 REGULAR, Before GST (exclusive), new app, credit ─────────────────
  BEGIN
    b0 := pg_temp.bal(sg);
    PERFORM public.process_purchase(p_id := px || '-R1', p_product_id := p1, p_quantity := 10, p_total_amount := 1050,
      p_supplier_id := sg, p_payment_type := 'CREDIT', p_date := '2026-12-01', p_notes := NULL, p_user_id := ur,
      p_tenant_id := tr, p_bill_no := px || '-B1', p_taxable_amount := 1000, p_tax_rate := 5, p_cgst_amount := 25,
      p_sgst_amount := 25, p_igst_amount := 0, p_itc_eligible := true, p_supplier_gstin := '32AAKFM4821C1ZQ',
      p_place_of_supply := '32', p_prices_include_gst := false);
    b1 := pg_temp.bal(sg);
    ok := pg_temp.cost(px || '-R1') = 100 AND b1 - b0 = 1050 AND pg_temp.gla(px || '-R1', '1200') = 1000
          AND pg_temp.gla(px || '-R1', '1250') = 50 AND pg_temp.gla(px || '-R1', '2000') = -1050;
    out := out || format(E'\n%s R1 regular exclusive: cost %s, owed +%s, GL %s | %s',
      CASE WHEN ok THEN 'PASS' ELSE 'FAIL' END, pg_temp.cost(px || '-R1'), b1 - b0, pg_temp.glsum(px || '-R1'), pg_temp.line(px || '-R1'));
  EXCEPTION WHEN OTHERS THEN out := out || E'\nFAIL R1: ' || SQLERRM;
  END;

  -- ── R2 REGULAR, With GST (inclusive), new app, cash ─────────────────────
  BEGIN
    PERFORM public.process_purchase(p_id := px || '-R2', p_product_id := p2, p_quantity := 24, p_total_amount := 6048,
      p_supplier_id := sg, p_payment_type := 'CASH', p_date := '2026-12-02', p_notes := NULL, p_user_id := ur,
      p_tenant_id := tr, p_bill_no := px || '-B2', p_taxable_amount := 5760, p_tax_rate := 5, p_cgst_amount := 144,
      p_sgst_amount := 144, p_igst_amount := 0, p_itc_eligible := true, p_supplier_gstin := '32AAKFM4821C1ZQ',
      p_place_of_supply := '32', p_prices_include_gst := true);
    ok := pg_temp.cost(px || '-R2') = 240 AND pg_temp.gla(px || '-R2', '1200') = 5760
          AND pg_temp.gla(px || '-R2', '1250') = 288 AND pg_temp.gla(px || '-R2', '1000') = -6048;
    out := out || format(E'\n%s R2 regular inclusive cash: cost %s, GL %s | %s',
      CASE WHEN ok THEN 'PASS' ELSE 'FAIL' END, pg_temp.cost(px || '-R2'), pg_temp.glsum(px || '-R2'), pg_temp.line(px || '-R2'));
  EXCEPTION WHEN OTHERS THEN out := out || E'\nFAIL R2: ' || SQLERRM;
  END;

  -- ── R3 round-off within 1.00 ────────────────────────────────────────────
  BEGIN
    PERFORM public.process_purchase(p_id := px || '-R3', p_product_id := p2, p_quantity := 10, p_total_amount := 1180.40,
      p_supplier_id := sg, p_payment_type := 'CREDIT', p_date := '2026-12-03', p_notes := NULL, p_user_id := ur,
      p_tenant_id := tr, p_bill_no := px || '-B3', p_taxable_amount := 1000, p_tax_rate := 18, p_cgst_amount := 90,
      p_sgst_amount := 90, p_igst_amount := 0, p_itc_eligible := true, p_supplier_gstin := '32AAKFM4821C1ZQ',
      p_place_of_supply := '32', p_prices_include_gst := false, p_round_off := 0.40);
    ok := pg_temp.cost(px || '-R3') = 100 AND pg_temp.gla(px || '-R3', '1200') = 1000.40
          AND pg_temp.gla(px || '-R3', '1250') = 180 AND pg_temp.gla(px || '-R3', '2000') = -1180.40;
    out := out || format(E'\n%s R3 round-off 0.40: cost %s, GL %s | %s',
      CASE WHEN ok THEN 'PASS' ELSE 'FAIL' END, pg_temp.cost(px || '-R3'), pg_temp.glsum(px || '-R3'), pg_temp.line(px || '-R3'));
  EXCEPTION WHEN OTHERS THEN out := out || E'\nFAIL R3: ' || SQLERRM;
  END;

  -- ── R4 round-off over 1.00: one line, the bill, and an edit ─────────────
  BEGIN
    PERFORM public.process_purchase(p_id := px || '-R4a', p_product_id := p1, p_quantity := 1, p_total_amount := 101.5,
      p_supplier_id := sg, p_payment_type := 'CREDIT', p_date := '2026-12-06', p_notes := NULL, p_user_id := ur,
      p_tenant_id := tr, p_bill_no := px || '-B4', p_round_off := 1.5);
    out := out || E'\nFAIL R4a: a 1.50 round-off was accepted';
  EXCEPTION WHEN OTHERS THEN
    out := out || format(E'\n%s R4a 1.50 on one line refused: %s', CASE WHEN SQLERRM LIKE 'PURCHASE_ROUND_OFF_TOO_BIG%' THEN 'PASS' ELSE 'FAIL' END, SQLERRM);
  END;
  BEGIN
    PERFORM public.process_purchase(p_id := px || '-R4b', p_product_id := p1, p_quantity := 1, p_total_amount := 100.80,
      p_supplier_id := sg, p_payment_type := 'CREDIT', p_date := '2026-12-03', p_notes := NULL, p_user_id := ur,
      p_tenant_id := tr, p_bill_no := px || '-B3', p_round_off := 0.80);
    out := out || E'\nFAIL R4b: a second line taking bill B3 to 1.20 was accepted';
  EXCEPTION WHEN OTHERS THEN
    out := out || format(E'\n%s R4b bill at 1.20 refused: %s', CASE WHEN SQLERRM LIKE 'PURCHASE_ROUND_OFF_TOO_BIG%' THEN 'PASS' ELSE 'FAIL' END, SQLERRM);
  END;
  BEGIN
    SELECT bill_id INTO v_bill FROM public.purchases WHERE id = px || '-R3';
    PERFORM public.edit_purchase_bill(tr, v_bill, sg, 'CREDIT', '2026-12-03', px || '-B3', jsonb_build_array(
      jsonb_build_object('id', px || '-R3', 'product_id', p2, 'quantity', 10, 'total_amount', 1181.5, 'round_off', 1.5,
        'taxable_amount', 1000, 'tax_rate', 18, 'cgst_amount', 90, 'sgst_amount', 90, 'igst_amount', 0,
        'prices_include_gst', false)), ur, NULL);
    out := out || E'\nFAIL R4c: edit_purchase_bill took a 1.50 round-off';
  EXCEPTION WHEN OTHERS THEN
    out := out || format(E'\n%s R4c edit to 1.50 refused: %s', CASE WHEN SQLERRM LIKE 'PURCHASE_ROUND_OFF_TOO_BIG%' THEN 'PASS' ELSE 'FAIL' END, SQLERRM);
  END;
  BEGIN
    UPDATE public.purchases SET round_off = 2 WHERE id = px || '-R3';
    out := out || E'\nFAIL R4d: the column took 2.00';
  EXCEPTION WHEN check_violation THEN out := out || E'\nPASS R4d column check refuses 2.00';
  END;

  -- ── R5 a line that does not add up, from a new app ──────────────────────
  BEGIN
    PERFORM public.process_purchase(p_id := px || '-R5', p_product_id := p2, p_quantity := 10, p_total_amount := 1000,
      p_supplier_id := sg, p_payment_type := 'CREDIT', p_date := '2026-12-06', p_notes := NULL, p_user_id := ur,
      p_tenant_id := tr, p_bill_no := px || '-B5', p_taxable_amount := 1000, p_tax_rate := 18, p_cgst_amount := 90,
      p_sgst_amount := 90, p_igst_amount := 0, p_prices_include_gst := false);
    out := out || E'\nFAIL R5: a before-GST total from a new app was accepted';
  EXCEPTION WHEN OTHERS THEN
    out := out || format(E'\n%s R5 total mismatch refused: %s', CASE WHEN SQLERRM LIKE 'PURCHASE_TOTAL_MISMATCH%' THEN 'PASS' ELSE 'FAIL' END, SQLERRM);
  END;

  -- ── R6 REGULAR, supplier without GSTIN: GST not claimable, so the stock
  --    costs what was paid (ONE rule) and nothing goes to 1250 ──────────────
  BEGIN
    PERFORM public.process_purchase(p_id := px || '-R6', p_product_id := p2, p_quantity := 10, p_total_amount := 1180,
      p_supplier_id := sn, p_payment_type := 'CREDIT', p_date := '2026-12-06', p_notes := NULL, p_user_id := ur,
      p_tenant_id := tr, p_bill_no := px || '-B6', p_taxable_amount := 1000, p_tax_rate := 18, p_cgst_amount := 90,
      p_sgst_amount := 90, p_igst_amount := 0, p_itc_eligible := false, p_prices_include_gst := true);
    ok := pg_temp.cost(px || '-R6') = 118 AND pg_temp.gla(px || '-R6', '1200') = 1180 AND pg_temp.gla(px || '-R6', '1250') = 0
          AND (SELECT itc_eligible FROM public.purchases WHERE id = px || '-R6') IS FALSE;
    out := out || format(E'\n%s R6 regular, no-GSTIN supplier: cost %s (one rule: what was paid), GL %s | %s',
      CASE WHEN ok THEN 'PASS' ELSE 'FAIL' END, pg_temp.cost(px || '-R6'), pg_temp.glsum(px || '-R6'), pg_temp.line(px || '-R6'));
  EXCEPTION WHEN OTHERS THEN out := out || E'\nFAIL R6: ' || SQLERRM;
  END;

  -- ── O1/O2 old client: today's web, no new params ────────────────────────
  BEGIN
    b0 := pg_temp.bal(sg);
    PERFORM public.process_purchase(p_id := px || '-O1', p_product_id := p1, p_quantity := 10, p_total_amount := 1000,
      p_supplier_id := sg, p_payment_type := 'CREDIT', p_date := '2026-12-05', p_notes := NULL, p_user_id := ur,
      p_tenant_id := tr, p_bill_no := px || '-BO1', p_taxable_amount := 1000, p_tax_rate := 18, p_cgst_amount := 90,
      p_sgst_amount := 90, p_igst_amount := 0, p_itc_eligible := true, p_supplier_gstin := '32AAKFM4821C1ZQ',
      p_place_of_supply := '32');
    b1 := pg_temp.bal(sg);
    PERFORM public.process_purchase(p_id := px || '-O2', p_product_id := p1, p_quantity := 5, p_total_amount := 500,
      p_supplier_id := sg, p_payment_type := 'CASH', p_date := '2026-12-09', p_notes := NULL, p_user_id := ur,
      p_tenant_id := tr, p_bill_no := px || '-BO2');
    ok := pg_temp.cost(px || '-O1') = 100 AND b1 - b0 = 1000 AND pg_temp.gla(px || '-O1', '1200') = 1000
          AND pg_temp.gla(px || '-O1', '1250') = 0 AND pg_temp.cost(px || '-O2') = 100
          AND (SELECT prices_include_gst FROM public.purchases WHERE id = px || '-O1') IS NULL;
    out := out || format(E'\n%s O1 old web, GST on top: cost %s, owed +%s, GL %s | %s\n     O2 old client no tax, cash: cost %s, GL %s',
      CASE WHEN ok THEN 'PASS' ELSE 'FAIL' END, pg_temp.cost(px || '-O1'), b1 - b0, pg_temp.glsum(px || '-O1'),
      pg_temp.line(px || '-O1'), pg_temp.cost(px || '-O2'), pg_temp.glsum(px || '-O2'));
  EXCEPTION WHEN OTHERS THEN out := out || E'\nFAIL O1/O2: ' || SQLERRM;
  END;

  -- ── D1/D2 desktop 1.6.31 shape: named params, its own keys, no new ones ─
  -- D1 exclusive shop setting: total = typed before GST, taxable = typed.
  -- D2 inclusive shop setting: total = typed with GST, taxable = total - GST.
  BEGIN
    PERFORM public.process_purchase(p_id := px || '-D1', p_product_id := p1, p_quantity := 10, p_total_amount := 1000,
      p_supplier_id := sg, p_payment_type := 'CREDIT', p_date := '2026-12-07', p_notes := NULL, p_user_id := ur,
      p_location_id := NULL, p_tenant_id := tr, p_bill_no := px || '-BD1', p_paid_amount := NULL,
      p_taxable_amount := 1000, p_tax_rate := 18, p_cgst_amount := 90, p_sgst_amount := 90, p_igst_amount := 0,
      p_itc_eligible := true, p_supplier_gstin := '32AAKFM4821C1ZQ', p_place_of_supply := '32');
    PERFORM public.process_purchase(p_id := px || '-D2', p_product_id := p2, p_quantity := 10, p_total_amount := 1180,
      p_supplier_id := sg, p_payment_type := 'CREDIT', p_date := '2026-12-08', p_notes := NULL, p_user_id := ur,
      p_location_id := NULL, p_tenant_id := tr, p_bill_no := px || '-BD2', p_paid_amount := NULL,
      p_taxable_amount := 1000, p_tax_rate := 18, p_cgst_amount := 90, p_sgst_amount := 90, p_igst_amount := 0,
      p_itc_eligible := true, p_supplier_gstin := '32AAKFM4821C1ZQ', p_place_of_supply := '32');
    ok := pg_temp.cost(px || '-D1') = 100 AND pg_temp.gla(px || '-D1', '1200') = 1000 AND pg_temp.gla(px || '-D1', '1250') = 0;
    out := out || format(E'\n%s D1 desktop exclusive saves: cost %s, GL %s | %s',
      CASE WHEN ok THEN 'PASS' ELSE 'FAIL' END, pg_temp.cost(px || '-D1'), pg_temp.glsum(px || '-D1'), pg_temp.line(px || '-D1'));
    -- Old client (no basis): costed exactly as production does, total / qty.
    out := out || format(E'\n%s D2 desktop inclusive saves: cost %s (production: 118), GL %s | %s',
      CASE WHEN pg_temp.cost(px || '-D2') = 118 AND pg_temp.gla(px || '-D2', '1200') = 1180
                AND pg_temp.gla(px || '-D2', '1250') = 0 THEN 'PASS' ELSE 'FAIL' END, pg_temp.cost(px || '-D2'),
      pg_temp.glsum(px || '-D2'), pg_temp.line(px || '-D2'));
  EXCEPTION WHEN OTHERS THEN out := out || E'\nFAIL D1/D2: ' || SQLERRM;
  END;

  -- ── D3 desktop edit_purchase_bill on an old-meaning bill: saves ─────────
  BEGIN
    SELECT bill_id INTO v_bill FROM public.purchases WHERE id = px || '-D1';
    PERFORM public.edit_purchase_bill(tr, v_bill, sg, 'CREDIT', '2026-12-07', px || '-BD1', jsonb_build_array(
      jsonb_build_object('id', px || '-D1', 'product_id', p1, 'quantity', 12, 'total_amount', 1200, 'unit_cost', 100,
        'notes', NULL, 'taxable_amount', 1200, 'tax_rate', 18, 'cgst_amount', 108, 'sgst_amount', 108, 'igst_amount', 0,
        'itc_eligible', true, 'supplier_gstin', '32AAKFM4821C1ZQ', 'place_of_supply', '32')), ur, NULL);
    ok := pg_temp.cost(px || '-D1') = 100 AND (SELECT total_amount FROM public.purchases WHERE id = px || '-D1') = 1200
          AND (SELECT prices_include_gst FROM public.purchases WHERE id = px || '-D1') IS NULL;
    out := out || format(E'\n%s D3 desktop edit, old-meaning bill: cost %s, GL %s | %s',
      CASE WHEN ok THEN 'PASS' ELSE 'FAIL' END, pg_temp.cost(px || '-D1'), pg_temp.glsum(px || '-D1'), pg_temp.line(px || '-D1'));
  EXCEPTION WHEN OTHERS THEN out := out || E'\nFAIL D3: ' || SQLERRM;
  END;

  -- ── D4 desktop edit_purchase_bill on a new-meaning bill with GST: refused
  BEGIN
    SELECT bill_id INTO v_bill FROM public.purchases WHERE id = px || '-R1';
    PERFORM public.edit_purchase_bill(tr, v_bill, sg, 'CREDIT', '2026-12-01', px || '-B1', jsonb_build_array(
      jsonb_build_object('id', px || '-R1', 'product_id', p1, 'quantity', 10, 'total_amount', 1050, 'unit_cost', 105,
        'notes', NULL, 'taxable_amount', 1050, 'tax_rate', 5, 'cgst_amount', 26.25, 'sgst_amount', 26.25, 'igst_amount', 0,
        'itc_eligible', true, 'supplier_gstin', '32AAKFM4821C1ZQ', 'place_of_supply', '32')), ur, NULL);
    out := out || E'\nFAIL D4: desktop re-taxed a with-GST line';
  EXCEPTION WHEN OTHERS THEN
    out := out || format(E'\n%s D4 desktop edit, new-meaning bill: %s', CASE WHEN SQLERRM LIKE 'PURCHASE_EDIT_NEEDS_UPDATE%' THEN 'PASS' ELSE 'FAIL' END, SQLERRM);
  END;

  -- ── E1 GST added later to an old bill, by the new app ───────────────────
  BEGIN
    PERFORM public.process_purchase(p_id := px || '-E1', p_product_id := p2, p_quantity := 10, p_total_amount := 1050,
      p_supplier_id := sg, p_payment_type := 'CREDIT', p_date := '2026-12-04', p_notes := NULL, p_user_id := ur,
      p_tenant_id := tr, p_bill_no := px || '-BE1');
    out := out || format(E'\n     E1 before: cost %s, GL %s', pg_temp.cost(px || '-E1'), pg_temp.glsum(px || '-E1'));
    b0 := pg_temp.bal(sg);
    SELECT bill_id INTO v_bill FROM public.purchases WHERE id = px || '-E1';
    PERFORM public.edit_purchase_bill(tr, v_bill, sg, 'CREDIT', '2026-12-04', px || '-BE1', jsonb_build_array(
      jsonb_build_object('id', px || '-E1', 'product_id', p2, 'quantity', 10, 'total_amount', 1050, 'unit_cost', 105,
        'taxable_amount', 1000, 'tax_rate', 5, 'cgst_amount', 25, 'sgst_amount', 25, 'igst_amount', 0,
        'itc_eligible', true, 'supplier_gstin', '32AAKFM4821C1ZQ', 'place_of_supply', '32',
        'prices_include_gst', true)), ur, NULL);
    b1 := pg_temp.bal(sg);
    ok := pg_temp.cost(px || '-E1') = 100 AND b1 = b0 AND pg_temp.gla(px || '-E1', '1200') = 1000
          AND pg_temp.gla(px || '-E1', '1250') = 50 AND pg_temp.gla(px || '-E1', '2000') = -1050;
    out := out || format(E'\n%s E1 GST added later (total kept 1050): cost %s, owed change %s, GL %s | %s',
      CASE WHEN ok THEN 'PASS' ELSE 'FAIL' END, pg_temp.cost(px || '-E1'), b1 - b0, pg_temp.glsum(px || '-E1'), pg_temp.line(px || '-E1'));
  EXCEPTION WHEN OTHERS THEN out := out || E'\nFAIL E1: ' || SQLERRM;
  END;

  -- ── X1 cancel a new-meaning bill ────────────────────────────────────────
  BEGIN
    b0 := pg_temp.bal(sg);
    j := public.delete_purchase(tr, px || '-R1', true);
    b1 := pg_temp.bal(sg);
    ok := (SELECT deleted_at FROM public.purchases WHERE id = px || '-R1') IS NOT NULL
          AND b0 - b1 = 1050 AND pg_temp.glsum(px || '-R1') = 'no journal';
    out := out || format(E'\n%s X1 cancel R1 (credit, split): owed -%s, GL %s, batch qty_remaining %s, answer %s',
      CASE WHEN ok THEN 'PASS' ELSE 'FAIL' END, b0 - b1, pg_temp.glsum(px || '-R1'),
      (SELECT qty_remaining FROM public.product_batches pb WHERE purchase_id = px || '-R1' LIMIT 1), j);
  EXCEPTION WHEN OTHERS THEN out := out || E'\nFAIL X1: ' || SQLERRM;
  END;

  -- ── X2 cancel a cash bill whose GST went to 1250 ─────────────────────────
  BEGIN
    j := public.delete_purchase(tr, px || '-R2', true);
    out := out || format(E'\n%s X2 cancel R2 (cash, split): GL %s, answer %s',
      CASE WHEN pg_temp.glsum(px || '-R2') = 'no journal' AND (SELECT deleted_at FROM public.purchases WHERE id = px || '-R2') IS NOT NULL
           THEN 'PASS' ELSE 'FAIL' END, pg_temp.glsum(px || '-R2'), j);
  EXCEPTION WHEN OTHERS THEN out := out || E'\nFAIL X2: ' || SQLERRM;
  END;

  -- ── C1/C2 composition shop ──────────────────────────────────────────────
  PERFORM set_config('request.jwt.claim.sub', uc, true);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', uc, 'role', 'authenticated')::text, true);
  BEGIN
    PERFORM public.process_purchase(p_id := px || '-C1', p_product_id := cp1, p_quantity := 10, p_total_amount := 1180,
      p_supplier_id := csg, p_payment_type := 'CREDIT', p_date := '2026-12-02', p_notes := NULL, p_user_id := uc,
      p_tenant_id := tc, p_bill_no := px || '-BC1', p_taxable_amount := 1000, p_tax_rate := 18, p_cgst_amount := 90,
      p_sgst_amount := 90, p_igst_amount := 0, p_itc_eligible := false, p_supplier_gstin := '32AAKFM4821C1ZQ',
      p_place_of_supply := '32', p_prices_include_gst := true);
    PERFORM public.process_purchase(p_id := px || '-C2', p_product_id := cp1, p_quantity := 5, p_total_amount := 500,
      p_supplier_id := csg, p_payment_type := 'CASH', p_date := '2026-12-03', p_notes := NULL, p_user_id := uc,
      p_tenant_id := tc, p_bill_no := px || '-BC2');
    ok := pg_temp.cost(px || '-C1') = 118 AND pg_temp.gla(px || '-C1', '1200') = 1180 AND pg_temp.gla(px || '-C1', '1250') = 0
          AND (SELECT itc_eligible FROM public.purchases WHERE id = px || '-C1') IS FALSE AND pg_temp.cost(px || '-C2') = 100;
    out := out || format(E'\n%s C1 composition with GST: cost %s, GL %s | %s\n     C2 composition no tax, cash: cost %s, GL %s',
      CASE WHEN ok THEN 'PASS' ELSE 'FAIL' END, pg_temp.cost(px || '-C1'), pg_temp.glsum(px || '-C1'),
      pg_temp.line(px || '-C1'), pg_temp.cost(px || '-C2'), pg_temp.glsum(px || '-C2'));
  EXCEPTION WHEN OTHERS THEN out := out || E'\nFAIL C1/C2: ' || SQLERRM;
  END;

  -- ── G1 GSTR-3B inward reminder lists, November, regular shop ────────────
  PERFORM set_config('request.jwt.claim.sub', ur, true);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', ur, 'role', 'authenticated')::text, true);
  BEGIN
    PERFORM public.process_purchase(p_id := px || '-N1', p_product_id := p1, p_quantity := 1, p_total_amount := 1000,
      p_supplier_id := sg, p_payment_type := 'CASH', p_date := '2026-11-03', p_notes := NULL, p_user_id := ur,
      p_tenant_id := tr, p_bill_no := px || '-BN1');
    PERFORM public.process_purchase(p_id := px || '-N2', p_product_id := p1, p_quantity := 1, p_total_amount := 1180,
      p_supplier_id := sg, p_payment_type := 'CASH', p_date := '2026-11-04', p_notes := NULL, p_user_id := ur,
      p_tenant_id := tr, p_taxable_amount := 1000, p_tax_rate := 18, p_cgst_amount := 90, p_sgst_amount := 90,
      p_igst_amount := 0, p_itc_eligible := true, p_supplier_gstin := '32AAKFM4821C1ZQ', p_place_of_supply := '32',
      p_prices_include_gst := true);
    PERFORM public.process_purchase(p_id := px || '-N3', p_product_id := p1, p_quantity := 1, p_total_amount := 1180,
      p_supplier_id := sn, p_payment_type := 'CASH', p_date := '2026-11-05', p_notes := NULL, p_user_id := ur,
      p_tenant_id := tr, p_bill_no := px || '-BN3', p_taxable_amount := 1000, p_tax_rate := 18, p_cgst_amount := 90,
      p_sgst_amount := 90, p_igst_amount := 0, p_prices_include_gst := true);
    j := public.get_gstr3b_inward(tr, '2026-11-01', '2026-11-30');
    ok := j #> '{not_recorded,bill_keys}' = jsonb_build_array((SELECT COALESCE(bill_id, id) FROM public.purchases WHERE id = px || '-N1'))
          AND j #> '{no_bill_no,bill_keys}' = jsonb_build_array((SELECT COALESCE(bill_id, id) FROM public.purchases WHERE id = px || '-N2'))
          AND j #> '{no_gstin,suppliers}' = jsonb_build_array(jsonb_build_object('id', sn, 'name', 'Supplier no GSTIN', 'bills', 1, 'tax', 180.00));
    out := out || format(E'\n%s G1 GSTR-3B lists: not_recorded %s, no_bill_no %s, no_gstin %s',
      CASE WHEN ok THEN 'PASS' ELSE 'FAIL' END, j -> 'not_recorded', j -> 'no_bill_no', j -> 'no_gstin');
    j := public.get_gstr3b_inward(tr, '2026-09-01', '2026-09-30');
    out := out || format(E'\n%s G2 empty month gives empty lists',
      CASE WHEN j #> '{not_recorded,bill_keys}' = '[]'::jsonb AND j #> '{no_bill_no,bill_keys}' = '[]'::jsonb
                AND j #> '{no_gstin,suppliers}' = '[]'::jsonb THEN 'PASS' ELSE 'FAIL' END);
  EXCEPTION WHEN OTHERS THEN out := out || E'\nFAIL G1: ' || SQLERRM;
  END;

  -- ── S1 the journals balance, every trial line ───────────────────────────
  out := out || format(E'\n%s S1 unbalanced trial journals: %s',
    CASE WHEN NOT EXISTS (SELECT 1 FROM public.gl_journals g JOIN public.gl_lines l ON l.journal_id = g.id
                           WHERE g.tenant_id IN (tr, tc) GROUP BY g.id
                          HAVING sum(COALESCE(l.debit, 0)) <> sum(COALESCE(l.credit, 0))) THEN 'PASS' ELSE 'FAIL' END,
    (SELECT count(*) FROM (SELECT g.id FROM public.gl_journals g JOIN public.gl_lines l ON l.journal_id = g.id
                            WHERE g.tenant_id IN (tr, tc) GROUP BY g.id
                           HAVING sum(COALESCE(l.debit, 0)) <> sum(COALESCE(l.credit, 0))) x));

  -- ── S2 ONE rule, every live trial line with stock ───────────────────────
  --    Dr 1200 = qty x unit cost + round-off; Dr 1200 + Dr 1250 = total;
  --    1250 > 0 exactly when the line is costed below what it paid.
  out := out || format(E'\n%s S2 one rule (1200 = qty x cost + round-off, 1200 + 1250 = total) on %s lines; off: %s',
    CASE WHEN NOT EXISTS (
      SELECT 1 FROM public.purchases p JOIN public.product_batches b ON b.purchase_id = p.id
       WHERE p.tenant_id IN (tr, tc) AND p.deleted_at IS NULL
         AND (abs(pg_temp.gla(p.id, '1200') - (round(p.quantity * b.unit_cost, 2) + COALESCE(p.round_off, 0))) > 0.01
              OR abs(pg_temp.gla(p.id, '1200') + pg_temp.gla(p.id, '1250') - p.total_amount) > 0.01
              OR (pg_temp.gla(p.id, '1250') > 0) <> (round(p.quantity * b.unit_cost, 2) + COALESCE(p.round_off, 0) < p.total_amount - 0.01)))
      THEN 'PASS' ELSE 'FAIL' END,
    (SELECT count(*) FROM public.purchases p JOIN public.product_batches b ON b.purchase_id = p.id
      WHERE p.tenant_id IN (tr, tc) AND p.deleted_at IS NULL),
    COALESCE((SELECT string_agg(format('%s qty %s cost %s ro %s total %s 1200 %s 1250 %s', p.id, p.quantity, b.unit_cost,
                 p.round_off, p.total_amount, pg_temp.gla(p.id, '1200'), pg_temp.gla(p.id, '1250')), '; ')
       FROM public.purchases p JOIN public.product_batches b ON b.purchase_id = p.id
      WHERE p.tenant_id IN (tr, tc) AND p.deleted_at IS NULL
        AND (abs(pg_temp.gla(p.id, '1200') - (round(p.quantity * b.unit_cost, 2) + COALESCE(p.round_off, 0))) > 0.01
             OR abs(pg_temp.gla(p.id, '1200') + pg_temp.gla(p.id, '1250') - p.total_amount) > 0.01)), 'none'));

  RAISE EXCEPTION 'TRIAL LOG (rolled back):%', out;
END
$trial$;
