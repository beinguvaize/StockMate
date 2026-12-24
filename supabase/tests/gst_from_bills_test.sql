-- ==============================================================
-- GST from what each bill saved: inward ITC, GSTR-1, Ask AI
-- ==============================================================
-- Exercises 20270149_gst_inward_and_gstr1_from_bills.sql.
--
-- Shop A, EXCLUSIVE, Kerala, regular GST, November 2026:
--   sales   18% bill, 5% + 12% bill, a credit bill with a stray INV-<sale>
--           row (ignored), an odd-paisa bill, inter-state B2B, a large
--           inter-state B2C, a bill with no saved rate (unknown), a formal
--           invoice (read as saved), a 0% bill, a voided bill, a return.
--   buys    saved CGST/SGST, saved IGST, saved tax with no credit (no GSTIN),
--           a line with nothing saved (never 18%), an old line with only a
--           rate, a deleted line, an October line; returns of half a line, of
--           a line with nothing saved (not netted) and of the October line.
-- Shop B, NONE, no GSTIN: an old rated purchase line is no credit.
-- Then: GSTR-3B outward old (20270147) == new on every shop and period,
-- GSTR-1 ties to GSTR-3B 3.1, Ask AI reads the same figures, refusals,
-- grants.
--
-- Self-contained: one DO block that ends in RAISE EXCEPTION (ALL OK or the
-- first failure), so nothing it writes can persist.

DO $test$
DECLARE
  ta uuid; tb uuid;
  ua text := gen_random_uuid()::text;
  ub text := gen_random_uuid()::text;
  j jsonb; o jsonb; g jsonb; x jsonb;
  v_err text;
  pass text[] := '{}';
  per record;
BEGIN
  CREATE OR REPLACE FUNCTION pg_temp.eq(label text, got jsonb, want jsonb) RETURNS void
  LANGUAGE plpgsql AS $f$
  BEGIN
    IF got IS DISTINCT FROM want
       AND NOT (jsonb_typeof(got) = 'number' AND jsonb_typeof(want) = 'number' AND got::text::numeric = want::text::numeric) THEN
      RAISE EXCEPTION 'FAIL %: got %, want %', label, got, want;
    END IF;
  END $f$;
  CREATE OR REPLACE FUNCTION pg_temp.n(v jsonb) RETURNS numeric LANGUAGE sql AS $f$ SELECT (v #>> '{}')::numeric $f$;

  -- A sale and its lines; a line is {rate, qty, price, hsn}. p_no_rate: the
  -- items JSON saved no taxRate.
  CREATE OR REPLACE FUNCTION pg_temp.sale(t uuid, p_id text, p_total numeric, p_lines jsonb,
                                          p_client text DEFAULT NULL, p_date text DEFAULT '2026-11-10',
                                          p_no_rate boolean DEFAULT false) RETURNS void
  LANGUAGE plpgsql AS $f$
  DECLARE l jsonb; k int := 0; items jsonb := '[]';
  BEGIN
    FOR l IN SELECT * FROM jsonb_array_elements(p_lines) LOOP
      items := items || jsonb_build_array(
        jsonb_build_object('name', 'Item', 'quantity', l->'qty', 'rate', l->'price')
        || CASE WHEN p_no_rate THEN '{}'::jsonb ELSE jsonb_build_object('taxRate', l->'rate') END);
    END LOOP;
    INSERT INTO public.sales (id, tenant_id, "totalAmount", items, "shopId", date, "paymentStatus")
    VALUES (p_id, t, p_total, items, p_client, p_date, 'PAID');
    FOR l IN SELECT * FROM jsonb_array_elements(p_lines) LOOP
      k := k + 1;
      INSERT INTO public.sale_items (tenant_id, sale_id, line_no, product_name, hsn_code, unit, quantity, rate, tax_rate)
      VALUES (t, p_id, k, 'Item ' || COALESCE(l->>'hsn', '-'), l->>'hsn', 'PCS', (l->>'qty')::numeric, (l->>'price')::numeric,
              CASE WHEN p_no_rate THEN 0 ELSE (l->>'rate')::numeric END);
    END LOOP;
  END $f$;

  INSERT INTO public.tenants (name, slug) VALUES ('GB A', 'gb-a-' || substr(md5(random()::text), 1, 8)) RETURNING id INTO ta;
  INSERT INTO public.tenants (name, slug) VALUES ('GB B', 'gb-b-' || substr(md5(random()::text), 1, 8)) RETURNING id INTO tb;
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES
    (ua, 'A owner', ta, ARRAY['OWNER']), (ub, 'B owner', tb, ARRAY['OWNER']);
  INSERT INTO public.business_profile (id, tenant_id, name, state, tax_mode, gst_no) VALUES
    ('GB-BP-A', ta, 'A', 'Kerala', 'EXCLUSIVE', '32AAAAA0000A1Z5'),
    ('GB-BP-B', tb, 'B', 'Kerala', 'NONE', NULL);
  INSERT INTO public.clients (id, tenant_id, name, state, gstin) VALUES
    ('GB-C-KA', ta, 'KA trader', 'Karnataka', '29ABCDE1234F1Z5'),
    ('GB-C-TN', ta, 'TN buyer', 'Tamil Nadu', NULL),
    ('GB-C-KL', ta, 'KL trader', 'Kerala', '32BBBBB1111B1Z5');

  -- -- shop A sales ------------------------------------------------------
  PERFORM pg_temp.sale(ta, 'GB-A1', 118,    '[{"rate":18,"qty":1,"price":100,"hsn":"3923"}]');
  PERFORM pg_temp.sale(ta, 'GB-A2', 322,    '[{"rate":5,"qty":2,"price":100,"hsn":"4823"},{"rate":12,"qty":1,"price":100,"hsn":"3924"}]');
  PERFORM pg_temp.sale(ta, 'GB-A3', 236,    '[{"rate":18,"qty":1,"price":100,"hsn":"3923"},{"rate":18,"qty":1,"price":100,"hsn":"4016"}]', 'GB-C-KL');
  -- The row process_sale writes for a credit bill, with a stray CGST/SGST.
  -- Its items carry a product rate (28%) the bill never charged: never read.
  INSERT INTO public.invoices (id, tenant_id, sale_id, invoice_number, grand_total, taxable_amount, cgst_amount, sgst_amount, igst_amount, items)
  VALUES ('INV-GB-A3', ta, 'GB-A3', 'GB/A3', 236, 68, 25, 25, 0,
          '[{"name":"Item","qty":1,"rate":100,"taxRate":28,"hsn_code":"9999"},{"name":"Item","qty":1,"rate":100,"taxRate":28}]');
  PERFORM pg_temp.sale(ta, 'GB-A4', 10.61,  '[{"rate":5,"qty":1,"price":10.10,"hsn":"0604"}]');
  PERFORM pg_temp.sale(ta, 'GB-A5', 1180,   '[{"rate":18,"qty":1,"price":1000,"hsn":"3923"}]', 'GB-C-KA');
  PERFORM pg_temp.sale(ta, 'GB-A6', 354000, '[{"rate":18,"qty":1,"price":300000,"hsn":"3923"}]', 'GB-C-TN');
  PERFORM pg_temp.sale(ta, 'GB-A7', 100,    '[{"rate":18,"qty":1,"price":100,"hsn":"3923"}]', NULL, '2026-11-12', true);
  PERFORM pg_temp.sale(ta, 'GB-A8', 1180,   '[{"rate":18,"qty":1,"price":1000,"hsn":"3923"}]');
  INSERT INTO public.invoices (id, tenant_id, sale_id, invoice_number, grand_total, taxable_amount, cgst_amount, sgst_amount, igst_amount)
  VALUES ('GB-INV-8', ta, 'GB-A8', 'GB/8', 1180, 1000, 90, 90, 0);
  PERFORM pg_temp.sale(ta, 'GB-A10', 118,   '[{"rate":18,"qty":1,"price":100,"hsn":"3923"}]');
  UPDATE public.sales SET voided_at = now() WHERE id = 'GB-A10';
  PERFORM pg_temp.sale(ta, 'GB-A11', 50,    '[{"rate":0,"qty":1,"price":50,"hsn":"0604"}]');
  INSERT INTO public.sales_returns (id, tenant_id, sale_id, total_amount, date, items)
  VALUES ('GB-R1', ta, 'GB-A1', 118, '2026-11-20', '[{"name":"Item","quantity":1,"rate":100,"taxRate":18}]');
  INSERT INTO public.sales_return_items (tenant_id, return_id, line_no, product_name, quantity, rate, tax_rate)
  VALUES (ta, 'GB-R1', 1, 'Item', 1, 100, 18);

  -- -- shop B (tax mode NONE) sales -----------------------------------------
  -- The bill charged no GST (its lines 0%), but its items JSON and the
  -- automatic INV-<sale> row carry the product's 18%, and that row a stray
  -- CGST/SGST; a formal invoice with tax too. GSTR-1 must show none of it.
  PERFORM pg_temp.sale(tb, 'GB-B1', 100, '[{"rate":18,"qty":1,"price":100,"hsn":"3923"}]');
  UPDATE public.sale_items SET tax_rate = 0 WHERE sale_id = 'GB-B1';
  INSERT INTO public.invoices (id, tenant_id, sale_id, invoice_number, grand_total, taxable_amount, cgst_amount, sgst_amount, igst_amount, items)
  VALUES ('INV-GB-B1', tb, 'GB-B1', 'GB/B1', 100, 84.75, 7.63, 7.62, 0, '[{"name":"Item","qty":1,"rate":100,"taxRate":18,"hsn_code":"3923"}]'),
         ('GB-INV-B1', tb, 'GB-B1', 'GB/B1F', 118, 100, 9, 9, 0, '[{"name":"Item","qty":1,"rate":100,"taxRate":18}]');

  -- -- shop A purchases ----------------------------------------------------
  INSERT INTO public.suppliers (id, tenant_id, name, gstin) VALUES
    ('GB-S-KL', ta, 'KL supplier', '32CCCCC2222C1Z5'),
    ('GB-S-TN', ta, 'TN supplier', '33DDDDD3333D1Z5'),
    ('GB-S-NO', ta, 'No GSTIN', NULL),
    ('GB-S-B',  tb, 'B supplier', '32EEEEE4444E1Z5');
  INSERT INTO public.purchases (id, tenant_id, bill_id, bill_no, supplier_id, total_amount, date, payment_type,
                                tax_rate, taxable_amount, cgst_amount, sgst_amount, igst_amount, itc_eligible, deleted_at) VALUES
    ('GB-P1', ta, 'B1', 'S-1', 'GB-S-KL', 1180, '2026-11-03', 'CASH',   18, 1000, 90, 90, NULL, true, NULL),
    ('GB-P2', ta, 'B2', NULL,  'GB-S-TN', 1120, '2026-11-04', 'CREDIT', 12, 1000, NULL, NULL, 120, true, NULL),
    ('GB-P3', ta, 'B3', 'S-3', 'GB-S-NO', 1050, '2026-11-05', 'CASH',    5, 1000, 25, 25, NULL, false, NULL),
    ('GB-P4', ta, 'B4', 'S-4', 'GB-S-KL', 5000, '2026-11-06', 'CASH', NULL, NULL, NULL, NULL, NULL, NULL, NULL),
    ('GB-P5', ta, 'B4', 'S-4', 'GB-S-KL', 1050, '2026-11-06', 'CASH',    5, NULL, NULL, NULL, NULL, NULL, NULL),
    ('GB-P6', ta, 'B6', 'S-6', 'GB-S-KL', 1180, '2026-11-07', 'CASH',   18, 1000, 90, 90, NULL, true, now()),
    ('GB-P7', ta, 'B7', 'S-7', 'GB-S-KL',  236, '2026-10-15', 'CASH',   18,  200, 18, 18, NULL, true, NULL),
    ('GB-PB', tb, 'BB', 'S-B', 'GB-S-B',   118, '2026-11-08', 'CASH',   18,  100, NULL, NULL, NULL, NULL, NULL);
  INSERT INTO public.purchase_returns (id, tenant_id, purchase_id, total_amount, date) VALUES
    ('GB-PR1', ta, 'GB-P1', 590,  '2026-11-20'),
    ('GB-PR2', ta, 'GB-P4', 1000, '2026-11-21'),
    ('GB-PR3', ta, 'GB-P7', 236,  '2026-11-05');

  PERFORM set_config('request.jwt.claim.sub', ua, true);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', ua, 'role', 'authenticated')::text, true);

  -- -- GSTR-3B outward: the new body gives 20270147's answer ---------------
  FOR per IN SELECT * FROM (VALUES ('2026-11-01'::date, '2026-11-30'::date), ('2026-10-01', '2026-12-31'),
                                   ('2026-11-10', '2026-11-10'), ('2026-11-13', '2026-11-19')) AS t(f, t) LOOP
    PERFORM pg_temp.eq('A outward old == new ' || per.f || '..' || per.t,
                       public.get_gstr3b_outward(ta, per.f, per.t), public.get_gstr3b_outward_old(ta, per.f, per.t));
  END LOOP;
  pass := array_append(pass, 'GSTR-3B outward: rows-based body equals 20270147 on four periods'::text);

  -- -- inward ----------------------------------------------------------------
  j := public.get_gstr3b_inward(ta, '2026-11-01', '2026-11-30');
  PERFORM pg_temp.eq('A itc', j->'itc', '{"igst":120,"cgst":52,"sgst":52,"cess":0}');
  PERFORM pg_temp.eq('A itc before returns', j->'itc_before_returns', '{"igst":120,"cgst":115,"sgst":115}');
  PERFORM pg_temp.eq('A ineligible', j->'ineligible', '{"igst":0,"cgst":25,"sgst":25}');
  pass := array_append(pass, 'inward: saved amounts as saved, old rate-only line on its rate, no-GSTIN line no credit'::text);
  PERFORM pg_temp.eq('A purchases', j->'purchases', '{"bills":4,"lines":5,"value":9400}');
  PERFORM pg_temp.eq('A recorded', j->'recorded', '{"bills":4,"lines":4,"value":4400,"taxable":4000,"igst":120,"cgst":140,"sgst":140,"tax":400}');
  -- 20270164 adds bill_keys / suppliers lists (own test); the counts stay exact.
  PERFORM pg_temp.eq('A not recorded', (j->'not_recorded') - 'bill_keys', '{"bills":1,"lines":1,"value":5000}');
  PERFORM pg_temp.eq('A from rate', j->'from_rate', '{"lines":1,"tax":50}');
  PERFORM pg_temp.eq('A no gstin', (j->'no_gstin') - 'suppliers', '{"bills":1,"lines":1,"tax":50}');
  PERFORM pg_temp.eq('A no bill no', (j->'no_bill_no') - 'bill_keys', '{"bills":1,"lines":1,"tax":120}');
  pass := array_append(pass, 'inward: nothing saved is counted with its value and carries no tax (never 18%); deleted and October lines out'::text);
  PERFORM pg_temp.eq('A returns', j->'returns', '{"count":3,"value":1826,"netted":2,"igst":0,"cgst":63,"sgst":63,"not_netted":1,"not_netted_value":1000}');
  pass := array_append(pass, 'inward: returns reverse their line pro rata, an earlier month''s line too; nothing-saved return counted, not netted'::text);
  PERFORM pg_temp.eq('A registration', j->'registration', '"REGULAR"');

  -- -- GSTR-1 ----------------------------------------------------------------
  g := public.get_gstr1_outward(ta, '2026-11-01', '2026-11-30');
  o := g->'gstr3b';
  PERFORM pg_temp.eq('G1 carries 3B', o, public.get_gstr3b_outward(ta, '2026-11-01', '2026-11-30'));
  PERFORM pg_temp.eq('G1 bill ids', (SELECT jsonb_agg(b->>'id' ORDER BY b->>'id') FROM jsonb_array_elements(g->'bills') b),
                     '["GB-A1","GB-A11","GB-A2","GB-A3","GB-A4","GB-A5","GB-A6","GB-A8"]');
  pass := array_append(pass, 'GSTR-1: counted bills only (no-rate and voided bills out)'::text);
  SELECT b INTO x FROM jsonb_array_elements(g->'bills') b WHERE b->>'id' = 'GB-A3';
  PERFORM pg_temp.eq('G1 A3', x - 'rates' - 'date' - 'party_name',
    '{"id":"GB-A3","invoice_no":"GB-A3","gstin":"32BBBBB1111B1Z5","b2b":true,"inter":false,"place_of_supply":"Kerala",
      "source":"LINES","value":236,"taxable":200,"tax":36,"igst":0,"cgst":18,"sgst":18}');
  pass := array_append(pass, 'GSTR-1: a credit bill is its own lines, never its INV-<sale> row'::text);
  SELECT b INTO x FROM jsonb_array_elements(g->'bills') b WHERE b->>'id' = 'GB-A8';
  PERFORM pg_temp.eq('G1 A8', x->'source', '"INVOICE"');
  PERFORM pg_temp.eq('G1 A8 no', x->'invoice_no', '"GB/8"');
  PERFORM pg_temp.eq('G1 A8 rates', x->'rates', '[{"rate":null,"taxable":1000,"igst":0,"cgst":90,"sgst":90}]');
  SELECT b INTO x FROM jsonb_array_elements(g->'bills') b WHERE b->>'id' = 'GB-A5';
  PERFORM pg_temp.eq('G1 A5', jsonb_build_array(x->'b2b', x->'inter', x->'igst', x->'gstin', x->'place_of_supply'),
                     '[true,true,180,"29ABCDE1234F1Z5","Karnataka"]');
  SELECT b INTO x FROM jsonb_array_elements(g->'bills') b WHERE b->>'id' = 'GB-A2';
  PERFORM pg_temp.eq('G1 A2 rates', x->'rates',
    '[{"rate":5,"taxable":200,"igst":0,"cgst":5,"sgst":5},{"rate":12,"taxable":100,"igst":0,"cgst":6,"sgst":6}]');
  SELECT b INTO x FROM jsonb_array_elements(g->'bills') b WHERE b->>'id' = 'GB-A6';
  PERFORM pg_temp.eq('G1 A6', jsonb_build_array(x->'b2b', x->'inter', x->'gstin', x->'igst', x->'value'), '[false,true,null,54000,354000]');
  pass := array_append(pass, 'GSTR-1: formal invoice as saved, B2B inter-state IGST, rate split as GSTR-3B, large B2C'::text);
  PERFORM pg_temp.eq('G1 returns', g->'returns', '{"count":1,"value":118,"taxable":100,"igst":0,"cgst":9,"sgst":9,"tax":18}');

  -- GSTR-1 less returns is GSTR-3B 3.1, head by head.
  PERFORM pg_temp.eq('tie taxable', to_jsonb(pg_temp.n(g#>'{totals,taxable}') - pg_temp.n(g#>'{returns,taxable}')),
                     to_jsonb(pg_temp.n(o#>'{section3_1,a,taxable}') + pg_temp.n(o#>'{section3_1,c,taxable}')));
  PERFORM pg_temp.eq('tie igst', to_jsonb(pg_temp.n(g#>'{totals,igst}') - pg_temp.n(g#>'{returns,igst}')), o#>'{section3_1,a,igst}');
  PERFORM pg_temp.eq('tie cgst', to_jsonb(pg_temp.n(g#>'{totals,cgst}') - pg_temp.n(g#>'{returns,cgst}')), o#>'{section3_1,a,cgst}');
  PERFORM pg_temp.eq('tie sgst', to_jsonb(pg_temp.n(g#>'{totals,sgst}') - pg_temp.n(g#>'{returns,sgst}')), o#>'{section3_1,a,sgst}');
  PERFORM pg_temp.eq('totals = bills', to_jsonb(pg_temp.n(g#>'{totals,taxable}')),
                     (SELECT to_jsonb(sum((b->>'taxable')::numeric)) FROM jsonb_array_elements(g->'bills') b));
  pass := array_append(pass, 'GSTR-1 less returns equals GSTR-3B 3.1 on taxable, IGST, CGST, SGST'::text);

  -- HSN: adds up to the bills; a bill's rate row spread over its lines.
  PERFORM pg_temp.eq('hsn taxable', (SELECT to_jsonb(sum((h->>'taxable')::numeric)) FROM jsonb_array_elements(g->'hsn') h), g#>'{totals,taxable}');
  PERFORM pg_temp.eq('hsn cgst', (SELECT to_jsonb(sum((h->>'cgst')::numeric)) FROM jsonb_array_elements(g->'hsn') h), g#>'{totals,cgst}');
  PERFORM pg_temp.eq('hsn igst', (SELECT to_jsonb(sum((h->>'igst')::numeric)) FROM jsonb_array_elements(g->'hsn') h), g#>'{totals,igst}');
  PERFORM pg_temp.eq('hsn 3923', (SELECT h - 'description' FROM jsonb_array_elements(g->'hsn') h WHERE h->>'hsn' = '3923'),
    '{"hsn":"3923","uqc":"PCS","rate":18,"qty":4,"taxable":301200,"igst":54180,"cgst":18,"sgst":18}');
  PERFORM pg_temp.eq('hsn 4016', (SELECT h - 'description' FROM jsonb_array_elements(g->'hsn') h WHERE h->>'hsn' = '4016'),
    '{"hsn":"4016","uqc":"PCS","rate":18,"qty":1,"taxable":100,"igst":0,"cgst":9,"sgst":9}');
  PERFORM pg_temp.eq('hsn none', (SELECT h FROM jsonb_array_elements(g->'hsn') h WHERE h->>'hsn' = '---'),
    '{"hsn":"---","description":null,"uqc":"NOS","rate":null,"qty":1,"taxable":1000,"igst":0,"cgst":90,"sgst":90}');
  pass := array_append(pass, 'GSTR-1 HSN: adds up to the bills, split by line, a bill with no rate split under ---'::text);
  PERFORM pg_temp.eq('G1 unknown', o#>'{unknown,rate_not_recorded,bills}', '1');

  -- -- Ask AI --------------------------------------------------------------
  x := public.ai_gst_input('2026-11-01', '2026-11-30');
  PERFORM pg_temp.eq('ai input', x - 'as_of' - 'period_from' - 'period_to',
    '{"bill_count":4,"invoice_value":9400,"recorded_bills":4,"recorded_value":4400,"taxable_value":4000,
      "cgst":140,"sgst":140,"igst":120,"input_gst":400,"not_recorded_bills":1,"not_recorded_value":5000,
      "no_gstin_bills":1,"no_gstin_gst":50,"no_bill_no_bills":1,"no_bill_no_gst":120,"not_claimable_gst":50,
      "returns_gst":126,"gstr3b_itc":224}');
  pass := array_append(pass, 'ai_gst_input: the inward figures, no assumed rate, ITC = GSTR-3B section 4'::text);
  x := public.ai_gst_screen_check('2026-11-01', '2026-11-30');
  PERFORM pg_temp.eq('ai screen', x->'screen_gst',
    to_jsonb(pg_temp.n(o#>'{section3_1,a,igst}') + pg_temp.n(o#>'{section3_1,a,cgst}') + pg_temp.n(o#>'{section3_1,a,sgst}')));
  PERFORM pg_temp.eq('ai books', x->'books_gst',
    (SELECT to_jsonb(sum(public.sale_gst_amount(s.id, 'EXCLUSIVE', s."totalAmount"))) FROM public.sales s
      WHERE s.tenant_id = ta AND s.voided_at IS NULL AND s.date::date BETWEEN '2026-11-01' AND '2026-11-30'));
  PERFORM pg_temp.eq('ai rest', jsonb_build_array(x->'bill_rounding', x->'bill_count', x->'screen_returns', x->'screen_left_out'), '[0,9,1,1]');
  pass := array_append(pass, 'ai_gst_screen_check: screen_gst is GSTR-3B 3.1(a), books unchanged'::text);

  -- -- shop B: not on regular GST -------------------------------------------
  PERFORM set_config('request.jwt.claim.sub', ub, true);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', ub, 'role', 'authenticated')::text, true);
  j := public.get_gstr3b_inward(tb, '2026-11-01', '2026-11-30');
  PERFORM pg_temp.eq('B itc', j->'itc', '{"igst":0,"cgst":0,"sgst":0,"cess":0}');
  PERFORM pg_temp.eq('B ineligible', j->'ineligible', '{"igst":0,"cgst":9,"sgst":9}');
  PERFORM pg_temp.eq('B registration', j->'registration', '"UNREGISTERED"');
  PERFORM pg_temp.eq('B outward old == new', public.get_gstr3b_outward(tb, '2026-11-01', '2026-11-30'),
                     public.get_gstr3b_outward_old(tb, '2026-11-01', '2026-11-30'));
  pass := array_append(pass, 'shop not on regular GST: an old rated line is no credit'::text);
  g := public.get_gstr1_outward(tb, '2026-11-01', '2026-11-30');
  PERFORM pg_temp.eq('B gstr1 bills', g->'bills', '[]');
  PERFORM pg_temp.eq('B gstr1 hsn', g->'hsn', '[]');
  PERFORM pg_temp.eq('B gstr1 totals', g->'totals', '{"bills":0,"value":0,"taxable":0,"igst":0,"cgst":0,"sgst":0,"tax":0}');
  PERFORM pg_temp.eq('B 3.1(a)', g#>'{gstr3b,section3_1,a}', '{"taxable":0,"igst":0,"cgst":0,"sgst":0,"cess":0}');
  PERFORM pg_temp.eq('B no-gst bills counted', g#>'{gstr3b,no_gst_shop,bills}', '1');
  pass := array_append(pass, 'NONE shop: GSTR-1 shows no tax, rate rows or HSN, whatever its invoice rows and items say'::text);

  -- -- refusals and grants ---------------------------------------------------
  BEGIN
    j := public.get_gstr3b_inward(ta, '2026-11-01', '2026-11-30');   -- signed in as B
    RAISE EXCEPTION 'FAIL inward another shop: allowed';
  EXCEPTION WHEN OTHERS THEN
    v_err := SQLERRM;
    IF v_err <> 'Access denied' THEN RAISE EXCEPTION 'FAIL inward another shop: %', v_err; END IF;
  END;
  BEGIN
    j := public.get_gstr1_outward(ta, '2026-11-01', '2026-11-30');
    RAISE EXCEPTION 'FAIL gstr1 another shop: allowed';
  EXCEPTION WHEN OTHERS THEN
    v_err := SQLERRM;
    IF v_err <> 'Access denied' THEN RAISE EXCEPTION 'FAIL gstr1 another shop: %', v_err; END IF;
  END;
  BEGIN
    PERFORM * FROM public.gst_outward_rows(ta, '2026-11-01', '2026-11-30');
    RAISE EXCEPTION 'FAIL rows another shop: allowed';
  EXCEPTION WHEN OTHERS THEN
    v_err := SQLERRM;
    IF v_err <> 'Access denied' THEN RAISE EXCEPTION 'FAIL rows another shop: %', v_err; END IF;
  END;
  BEGIN
    j := public.get_gstr3b_inward(tb, '2026-11-30', '2026-11-01');
    RAISE EXCEPTION 'FAIL inward bad period: allowed';
  EXCEPTION WHEN OTHERS THEN
    v_err := SQLERRM;
    IF v_err NOT LIKE 'GSTR3B_PERIOD_INVALID:%' THEN RAISE EXCEPTION 'FAIL inward bad period: %', v_err; END IF;
  END;
  BEGIN
    j := public.get_gstr1_outward(tb, '2026-11-30', '2026-11-01');
    RAISE EXCEPTION 'FAIL gstr1 bad period: allowed';
  EXCEPTION WHEN OTHERS THEN
    v_err := SQLERRM;
    IF v_err NOT LIKE 'GSTR1_PERIOD_INVALID:%' THEN RAISE EXCEPTION 'FAIL gstr1 bad period: %', v_err; END IF;
  END;
  pass := array_append(pass, 'refused: another shop (inward, GSTR-1, rows), a period that ends before it starts'::text);

  IF has_function_privilege('authenticated', 'public.gst_outward_rows(uuid,date,date)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.gst_shop_settings(uuid)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.get_gstr1_outward(uuid,date,date)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.get_gstr3b_inward(uuid,date,date)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.ai_gst_input(date,date)', 'EXECUTE')
     OR NOT has_function_privilege('authenticated', 'public.get_gstr1_outward(uuid,date,date)', 'EXECUTE')
     OR NOT has_function_privilege('authenticated', 'public.get_gstr3b_inward(uuid,date,date)', 'EXECUTE')
     OR NOT has_function_privilege('authenticated', 'public.ai_gst_input(date,date)', 'EXECUTE')
     OR NOT has_function_privilege('authenticated', 'public.ai_gst_screen_check(date,date)', 'EXECUTE') THEN
    RAISE EXCEPTION 'FAIL grants: internal helpers closed, readers signed-in only';
  END IF;
  pass := array_append(pass, 'grants: internal helpers closed to every caller, readers signed-in only'::text);

  RAISE EXCEPTION 'ALL OK (% checks): %', array_length(pass, 1), array_to_string(pass, ' | ');
END
$test$;
