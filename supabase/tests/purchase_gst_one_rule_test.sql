-- ==============================================================
-- Purchase GST: ONE rule for stock cost and the GL (20270163 + 20270165)
-- ==============================================================
-- The owner's rule (7 Dec 2026): a line's stock is costed before GST if and
-- only if its GST is posted to 1250 Input GST Receivable; otherwise at the
-- full amount paid, less round-off. Run by purchase_gst_local.sh after
-- 20270165, with the GL trigger live, through the RPCs the apps call.
--
-- For every line below:
--   * Dr 1200 = round(quantity x batch unit cost, 2) + round-off
--   * Dr 1250 > 0  <=>  batch unit cost = (total - round-off - GST) / qty
--   * an older app's line (no "Prices on the bill are") costs
--     total_amount / quantity, production's process_purchase rule, and its
--     edits keep the unit cost the app sent, production's edit_purchase rule.
--
-- Shapes: new app Before / With GST with a GSTIN supplier, round-off, a
-- supplier with no GSTIN, composition, today's web, desktop 1.6.31 exclusive
-- and inclusive, no tax, an odd quantity, GST added later, a desktop edit of
-- an older line. One DO block that always ends in RAISE EXCEPTION.

DO $test$
DECLARE
  s public.pgst_shop;
  r record;
  v_bill text;
  n int := 0;
BEGIN
  SELECT * INTO s FROM public.pgst_shop WHERE shop = 'B';
  INSERT INTO public.tenants (id, name) VALUES (s.tenant, 'Shop B');   -- seeds the chart, 1250 included
  INSERT INTO public.suppliers (id, tenant_id, name, gstin) VALUES ('SUP-B-NOGSTIN', s.tenant, 'No GSTIN', NULL);
  PERFORM set_config('request.jwt.claim.sub', s.usr, true);

  CREATE TEMP TABLE one_rule (id text PRIMARY KEY, shape text, old_app boolean, want_cost numeric);

  CREATE FUNCTION pg_temp.buy(p_id text, p_shape text, p_old boolean, p_want numeric, p_prod text, p_sup text,
    p_qty numeric, p_total numeric, p_taxable numeric, p_rate numeric, p_half numeric, p_basis boolean,
    p_round numeric, p_pay text, p_date text) RETURNS void LANGUAGE plpgsql AS $f$
  DECLARE s public.pgst_shop;
  BEGIN
    SELECT * INTO s FROM public.pgst_shop WHERE shop = 'B';
    IF p_old THEN
      -- exactly the named parameters an older app sends: none of the new ones
      PERFORM public.process_purchase(p_id := p_id, p_product_id := p_prod, p_quantity := p_qty,
        p_total_amount := p_total, p_supplier_id := p_sup, p_payment_type := p_pay, p_date := p_date,
        p_notes := NULL, p_user_id := s.usr, p_location_id := NULL, p_tenant_id := s.tenant, p_bill_no := p_id,
        p_paid_amount := NULL, p_taxable_amount := p_taxable, p_tax_rate := p_rate,
        p_cgst_amount := p_half, p_sgst_amount := p_half, p_igst_amount := CASE WHEN p_rate IS NOT NULL THEN 0 END,
        p_itc_eligible := CASE WHEN p_rate IS NOT NULL THEN true END, p_supplier_gstin := NULL,
        p_place_of_supply := CASE WHEN p_rate IS NOT NULL THEN '32' END);
    ELSE
      PERFORM public.process_purchase(p_id := p_id, p_product_id := p_prod, p_quantity := p_qty,
        p_total_amount := p_total, p_supplier_id := p_sup, p_payment_type := p_pay, p_date := p_date,
        p_notes := NULL, p_user_id := s.usr, p_tenant_id := s.tenant, p_bill_no := p_id,
        p_taxable_amount := p_taxable, p_tax_rate := p_rate, p_cgst_amount := p_half, p_sgst_amount := p_half,
        p_igst_amount := CASE WHEN p_rate IS NOT NULL THEN 0 END, p_itc_eligible := CASE WHEN p_rate IS NOT NULL THEN true END,
        p_place_of_supply := CASE WHEN p_rate IS NOT NULL THEN '32' END,
        p_prices_include_gst := p_basis, p_round_off := p_round);
    END IF;
    INSERT INTO pg_temp.one_rule VALUES (p_id, p_shape, p_old, p_want);
  END $f$;

  --                    id       shape                               old    want   prod  supplier          qty  total    taxable rate half  basis  round  pay       date
  PERFORM pg_temp.buy('OR-1', 'new, Before GST, GSTIN supplier',    false, 100,    s.p1, s.supplier,       10, 1050,    1000,   5,   25,   false, NULL, 'CREDIT', '2026-12-10');
  PERFORM pg_temp.buy('OR-2', 'new, With GST, GSTIN supplier, cash', false, 240,   s.p2, s.supplier,       24, 6048,    5760,   5,   144,  true,  NULL, 'CASH',   '2026-12-11');
  PERFORM pg_temp.buy('OR-3', 'new, round-off 0.40',                false, 100,    s.p2, s.supplier,       10, 1180.40, 1000,   18,  90,   false, 0.40, 'CREDIT', '2026-12-12');
  PERFORM pg_temp.buy('OR-4', 'new, supplier with no GSTIN',        false, 118,    s.p2, 'SUP-B-NOGSTIN', 10, 1180,    1000,   18,  90,   true,  NULL, 'CREDIT', '2026-12-13');
  PERFORM pg_temp.buy('OR-5', 'new, no GSTIN, round-off -0.40',     false, 118,    s.p2, 'SUP-B-NOGSTIN', 10, 1179.60, 1000,   18,  90,   true,  -0.40, 'CREDIT', '2026-12-14');
  PERFORM pg_temp.buy('OR-6', 'today''s web, GST on top',           true,  100,    s.p1, s.supplier,       10, 1000,    1000,   18,  90,   NULL,  NULL, 'CREDIT', '2026-12-15');
  PERFORM pg_temp.buy('OR-7', 'desktop 1.6.31, inclusive',          true,  118,    s.p2, s.supplier,       10, 1180,    1000,   18,  90,   NULL,  NULL, 'CREDIT', '2026-12-16');
  PERFORM pg_temp.buy('OR-8', 'old app, no tax, cash',              true,  50,     s.p1, s.supplier,       10, 500,     NULL,   NULL, NULL, NULL,  NULL, 'CASH',   '2026-12-17');
  PERFORM pg_temp.buy('OR-9', 'old app, odd quantity',              true,  1708/18.0, s.p2, s.supplier,    18, 1708,    1708,   18,  153.72, NULL, NULL, 'CREDIT', '2026-12-18');
  PERFORM pg_temp.buy('OR-10', 'new, odd quantity, With GST',       false, 1708/18.0, s.p2, s.supplier,    18, 2015.44, 1708,   18,  153.72, true, NULL, 'CREDIT', '2026-12-19');

  -- Composition: GST paid for good, costed at what was paid.
  UPDATE public.business_profile SET gst_registration_type = 'COMPOSITION' WHERE tenant_id = s.tenant;
  PERFORM pg_temp.buy('OR-11', 'composition, With GST',             false, 118,    s.p2, s.supplier,       10, 1180,    1000,   18,  90,   true,  NULL, 'CREDIT', '2026-12-20');
  UPDATE public.business_profile SET gst_registration_type = NULL WHERE tenant_id = s.tenant;

  -- GST added later to an older line, by the new app: total kept, re-costed
  -- and re-posted by the same rule.
  PERFORM pg_temp.buy('OR-12', 'GST added later (was no tax)',      true,  100,    s.p2, s.supplier,       10, 1050,    NULL,   NULL, NULL, NULL,  NULL, 'CREDIT', '2026-12-21');
  IF (SELECT unit_cost FROM public.product_batches WHERE purchase_id = 'OR-12') <> 105 THEN
    RAISE EXCEPTION 'FAIL OR-12 before: cost %', (SELECT unit_cost FROM public.product_batches WHERE purchase_id = 'OR-12');
  END IF;
  SELECT bill_id INTO v_bill FROM public.purchases WHERE id = 'OR-12';
  PERFORM public.edit_purchase_bill(s.tenant, v_bill, s.supplier, 'CREDIT', '2026-12-21', 'OR-12', jsonb_build_array(
    jsonb_build_object('id', 'OR-12', 'product_id', s.p2, 'quantity', 10, 'total_amount', 1050, 'unit_cost', 105,
      'taxable_amount', 1000, 'tax_rate', 5, 'cgst_amount', 25, 'sgst_amount', 25, 'igst_amount', 0,
      'itc_eligible', true, 'place_of_supply', '32', 'prices_include_gst', true)), s.usr, NULL);
  UPDATE pg_temp.one_rule SET old_app = false WHERE id = 'OR-12';

  -- A desktop 1.6.31 edit of its own inclusive line: the unit cost it sends
  -- is kept (production's edit rule), here 12 at 1416 = 118 each.
  SELECT bill_id INTO v_bill FROM public.purchases WHERE id = 'OR-7';
  PERFORM public.edit_purchase_bill(s.tenant, v_bill, s.supplier, 'CREDIT', '2026-12-16', 'OR-7', jsonb_build_array(
    jsonb_build_object('id', 'OR-7', 'product_id', s.p2, 'quantity', 12, 'total_amount', 1416, 'unit_cost', 118,
      'notes', NULL, 'taxable_amount', 1200, 'tax_rate', 18, 'cgst_amount', 108, 'sgst_amount', 108, 'igst_amount', 0,
      'itc_eligible', true, 'place_of_supply', '32')), s.usr, NULL);

  -- ── the checks, every line ────────────────────────────────────────────────
  FOR r IN
    SELECT o.id, o.shape, o.old_app, o.want_cost, p.quantity, p.total_amount, p.round_off, p.prices_include_gst,
           COALESCE(p.cgst_amount, 0) + COALESCE(p.sgst_amount, 0) + COALESCE(p.igst_amount, 0) AS gst,
           b.unit_cost, public.purchase_line_input_gst(p) AS input_gst,
           (SELECT COALESCE(sum(l.debit - l.credit), 0) FROM public.gl_journals j JOIN public.gl_lines l ON l.journal_id = j.id
             WHERE j.reference_type = 'PURCHASE' AND j.reference_id = p.id AND l.account_id = public.gl_account_id(p.tenant_id, '1200')) AS inv,
           (SELECT COALESCE(sum(l.debit - l.credit), 0) FROM public.gl_journals j JOIN public.gl_lines l ON l.journal_id = j.id
             WHERE j.reference_type = 'PURCHASE' AND j.reference_id = p.id AND l.account_id = public.gl_account_id(p.tenant_id, '1250')) AS itc
      FROM pg_temp.one_rule o JOIN public.purchases p ON p.id = o.id
      JOIN public.product_batches b ON b.purchase_id = p.id
     ORDER BY o.id
  LOOP
    n := n + 1;
    IF r.unit_cost <> round(r.want_cost, 4) THEN
      RAISE EXCEPTION 'FAIL % (%): cost %, want %', r.id, r.shape, r.unit_cost, round(r.want_cost, 4);
    END IF;
    -- Dr 1200 = quantity x unit cost + round-off (to the paisa: the unit cost
    -- is kept to 4 places)
    IF abs(r.inv - (round(r.quantity * r.unit_cost, 2) + COALESCE(r.round_off, 0))) > 0.01 THEN
      RAISE EXCEPTION 'FAIL % (%): Dr 1200 % but qty % x cost % + round-off % = %', r.id, r.shape, r.inv,
        r.quantity, r.unit_cost, COALESCE(r.round_off, 0), round(r.quantity * r.unit_cost, 2) + COALESCE(r.round_off, 0);
    END IF;
    -- 1250 is exactly the shared rule's amount, and is what the cost left out
    IF r.itc <> r.input_gst
       OR (r.itc > 0) IS DISTINCT FROM (round(r.quantity * r.unit_cost, 2) < r.total_amount - COALESCE(r.round_off, 0) - 0.01)
       OR r.inv + r.itc <> r.total_amount THEN
      RAISE EXCEPTION 'FAIL % (%): 1250 %, rule %, 1200 %, total %', r.id, r.shape, r.itc, r.input_gst, r.inv, r.total_amount;
    END IF;
    -- an older app's line: production's rule, total / quantity
    IF r.old_app AND r.unit_cost <> round(r.total_amount / r.quantity, 4) THEN
      RAISE EXCEPTION 'FAIL % (%): an older app''s line costs %, production would cost %', r.id, r.shape,
        r.unit_cost, round(r.total_amount / r.quantity, 4);
    END IF;
  END LOOP;
  IF n <> 12 THEN
    RAISE EXCEPTION 'FAIL setup: % of 12 lines checked', n;
  END IF;
  -- the two lines with no GSTIN, composition and every older line used no 1250
  IF EXISTS (SELECT 1 FROM pg_temp.one_rule o JOIN public.purchases p ON p.id = o.id
              WHERE o.id IN ('OR-4', 'OR-5', 'OR-6', 'OR-7', 'OR-8', 'OR-9', 'OR-11') AND public.purchase_line_input_gst(p) <> 0) THEN
    RAISE EXCEPTION 'FAIL a line that cannot claim its GST put some in 1250';
  END IF;

  RAISE EXCEPTION 'ALL OK (% lines)', n;
END
$test$;
