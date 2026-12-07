-- ==============================================================
-- GSTR-3B outward test: get_gstr3b_outward reads what each bill charged
-- ==============================================================
-- Exercises 20270147_gstr3b_outward_from_bills.sql.
--
-- Three throwaway shops, November 2026:
--   X  EXCLUSIVE, Kerala
--      zero-GST bill, 18% bill, mixed 5% + 12% bill, a bill whose split
--      has an odd paisa, inter-state to an unregistered party (3.2) and to a
--      registered one (not 3.2), a voided, a deleted and an October bill
--      (all left out), a return (netted), a line with no saved rate, a bill
--      with no lines and no tax, a bill whose GST is above its total (all
--      unknown), a bill that saved its tax but no lines, a formal invoice
--      that saved IGST (read as saved), a credit bill's INV-<sale> row with
--      a stray CGST (ignored), a line with cess (counted).
--   Y  INCLUSIVE, Kerala: tax taken out of the price; 0% part goes to 3.1(c).
--   Z  NONE: no GST at all; the value comes back on its own, net of a return.
-- Then: another shop's login refused, a bad period refused, one signature,
-- signed-in only.
--
-- Self-contained: one DO block that ends in RAISE EXCEPTION (ALL OK or the
-- first failure), so nothing it writes can persist. Run with psql -f; over MCP
-- run the DO block alone.

DO $test$
DECLARE
  tx uuid; ty uuid; tz uuid;
  ux text := gen_random_uuid()::text;
  uy text := gen_random_uuid()::text;
  uz text := gen_random_uuid()::text;
  j jsonb;
  v_err text;
  pass text[] := '{}';
BEGIN
  CREATE OR REPLACE FUNCTION pg_temp.eq(label text, got jsonb, want jsonb) RETURNS void
  LANGUAGE plpgsql AS $f$
  BEGIN
    IF got IS DISTINCT FROM want
       AND NOT (jsonb_typeof(got) = 'number' AND jsonb_typeof(want) = 'number' AND got::text::numeric = want::text::numeric) THEN
      RAISE EXCEPTION 'FAIL %: got %, want %', label, got, want;
    END IF;
  END $f$;

  -- One sale and its line rows. A line is {rate, qty, price, cess}; the
  -- items JSON carries taxRate unless p_no_rate (a line that saved no rate).
  CREATE OR REPLACE FUNCTION pg_temp.sale(t uuid, p_id text, p_total numeric, p_lines jsonb,
                                          p_client text DEFAULT NULL, p_date text DEFAULT '2026-11-10',
                                          p_tax numeric DEFAULT NULL, p_no_rate boolean DEFAULT false) RETURNS void
  LANGUAGE plpgsql AS $f$
  DECLARE l jsonb; n int := 0; items jsonb := '[]';
  BEGIN
    FOR l IN SELECT * FROM jsonb_array_elements(COALESCE(p_lines, '[]')) LOOP
      items := items || jsonb_build_array(
        jsonb_build_object('id', 'P', 'name', 'Item', 'quantity', l->'qty', 'rate', l->'price', 'cess', COALESCE(l->'cess', '0'))
        || CASE WHEN p_no_rate THEN '{}'::jsonb ELSE jsonb_build_object('taxRate', l->'rate') END);
    END LOOP;
    INSERT INTO public.sales (id, tenant_id, "totalAmount", tax, items, "shopId", date, "paymentStatus")
    VALUES (p_id, t, p_total, p_tax, CASE WHEN p_lines IS NULL THEN '[]'::jsonb ELSE items END, p_client, p_date, 'PAID');
    FOR l IN SELECT * FROM jsonb_array_elements(COALESCE(p_lines, '[]')) LOOP
      n := n + 1;
      INSERT INTO public.sale_items (tenant_id, sale_id, line_no, product_name, quantity, rate, tax_rate, cess_rate)
      VALUES (t, p_id, n, 'Item', (l->>'qty')::numeric, (l->>'price')::numeric,
              CASE WHEN p_no_rate THEN 0 ELSE (l->>'rate')::numeric END, COALESCE((l->>'cess')::numeric, 0));
    END LOOP;
  END $f$;

  INSERT INTO public.tenants (name, slug) VALUES ('G3B X', 'g3b-x-' || substr(md5(random()::text), 1, 8)) RETURNING id INTO tx;
  INSERT INTO public.tenants (name, slug) VALUES ('G3B Y', 'g3b-y-' || substr(md5(random()::text), 1, 8)) RETURNING id INTO ty;
  INSERT INTO public.tenants (name, slug) VALUES ('G3B Z', 'g3b-z-' || substr(md5(random()::text), 1, 8)) RETURNING id INTO tz;
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES
    (ux, 'X owner', tx, ARRAY['OWNER']), (uy, 'Y owner', ty, ARRAY['OWNER']), (uz, 'Z owner', tz, ARRAY['OWNER']);
  INSERT INTO public.business_profile (id, tenant_id, name, state, tax_mode) VALUES
    ('G3B-BP-X', tx, 'X', 'Kerala', 'EXCLUSIVE'),
    ('G3B-BP-Y', ty, 'Y', 'Kerala', 'INCLUSIVE'),
    ('G3B-BP-Z', tz, 'Z', 'Kerala', 'NONE');
  INSERT INTO public.clients (id, tenant_id, name, state, gstin) VALUES
    ('G3B-C-TN', tx, 'TN walk-in', 'Tamil Nadu', NULL),
    ('G3B-C-KA', tx, 'KA trader', 'Karnataka', '29ABCDE1234F1Z5'),
    ('G3B-C-KL', tx, 'KL trader', 'kerala ', NULL);

  -- -- shop X ------------------------------------------------------------
  PERFORM pg_temp.sale(tx, 'G3B-X1', 100,    '[{"rate":0,"qty":1,"price":100}]');
  PERFORM pg_temp.sale(tx, 'G3B-X2', 118,    '[{"rate":18,"qty":1,"price":100}]');
  PERFORM pg_temp.sale(tx, 'G3B-X3', 322,    '[{"rate":5,"qty":2,"price":100},{"rate":12,"qty":1,"price":100}]');
  PERFORM pg_temp.sale(tx, 'G3B-X4', 10.61,  '[{"rate":5,"qty":1,"price":10.10}]');
  PERFORM pg_temp.sale(tx, 'G3B-X5', 1180,   '[{"rate":18,"qty":1,"price":1000}]', 'G3B-C-TN');
  PERFORM pg_temp.sale(tx, 'G3B-X6', 560,    '[{"rate":12,"qty":1,"price":500}]', 'G3B-C-KA');
  PERFORM pg_temp.sale(tx, 'G3B-X7', 118,    '[{"rate":18,"qty":1,"price":100}]');
  -- Voided the way void_sale did before it set a status: voided_at only.
  UPDATE public.sales SET voided_at = now() WHERE id = 'G3B-X7';
  PERFORM pg_temp.sale(tx, 'G3B-X8', 118,    '[{"rate":18,"qty":1,"price":100}]');
  UPDATE public.sales SET deleted_at = now() WHERE id = 'G3B-X8';
  PERFORM pg_temp.sale(tx, 'G3B-X9', 236,    NULL, NULL, '2026-11-12', 36);
  PERFORM pg_temp.sale(tx, 'G3B-X10', 100,   '[{"rate":18,"qty":1,"price":100}]', NULL, '2026-11-12', NULL, true);
  PERFORM pg_temp.sale(tx, 'G3B-X11', 50,    NULL);
  PERFORM pg_temp.sale(tx, 'G3B-X13', 118,   '[{"rate":18,"qty":1,"price":100}]', NULL, '2026-10-31');
  PERFORM pg_temp.sale(tx, 'G3B-X14', 1180,  '[{"rate":18,"qty":1,"price":1000}]', 'G3B-C-KL');
  INSERT INTO public.invoices (id, tenant_id, sale_id, invoice_number, grand_total, taxable_amount, cgst_amount, sgst_amount, igst_amount, is_interstate, place_of_supply)
  VALUES ('G3B-INV-14', tx, 'G3B-X14', 'G3B/1', 1180, 1000, 0, 0, 180, true, 'Karnataka');
  PERFORM pg_temp.sale(tx, 'G3B-X15', 118,   '[{"rate":18,"qty":1,"price":100}]', 'G3B-C-KL');
  INSERT INTO public.invoices (id, tenant_id, sale_id, invoice_number, grand_total, taxable_amount, cgst_amount, sgst_amount, igst_amount)
  VALUES ('INV-G3B-X15', tx, 'G3B-X15', 'G3B/2', 118, 68, 25, 25, 0);
  PERFORM pg_temp.sale(tx, 'G3B-X16', 50,    '[{"rate":18,"qty":1,"price":1000}]');
  PERFORM pg_temp.sale(tx, 'G3B-X17', 118,   '[{"rate":18,"qty":1,"price":100,"cess":12}]');
  INSERT INTO public.sales_returns (id, tenant_id, sale_id, total_amount, date, items)
  VALUES ('G3B-R1', tx, 'G3B-X2', 118, '2026-11-20', '[{"name":"Item","quantity":1,"rate":100,"taxRate":18}]');
  INSERT INTO public.sales_return_items (tenant_id, return_id, line_no, product_name, quantity, rate, tax_rate)
  VALUES (tx, 'G3B-R1', 1, 'Item', 1, 100, 18);

  PERFORM set_config('request.jwt.claim.sub', ux, true);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', ux, 'role', 'authenticated')::text, true);
  j := public.get_gstr3b_outward(tx, '2026-11-01', '2026-11-30');

  PERFORM pg_temp.eq('X 3.1a taxable', j#>'{section3_1,a,taxable}', '3210.10');
  PERFORM pg_temp.eq('X 3.1a igst',    j#>'{section3_1,a,igst}',    '420');
  PERFORM pg_temp.eq('X 3.1a cgst',    j#>'{section3_1,a,cgst}',    '47.26');
  PERFORM pg_temp.eq('X 3.1a sgst',    j#>'{section3_1,a,sgst}',    '47.25');
  PERFORM pg_temp.eq('X 3.1c taxable', j#>'{section3_1,c,taxable}', '100');
  pass := array_append(pass, 'X 3.1(a)/(c): zero-GST bill in (c), return netted, void/deleted/October left out, paise as billed'::text);
  PERFORM pg_temp.eq('X 3.2', j->'section3_2', '[{"place_of_supply":"Karnataka","taxable":1000,"igst":180,"bills":1},
                                     {"place_of_supply":"Tamil Nadu","taxable":1000,"igst":180,"bills":1}]');
  pass := array_append(pass, 'X 3.2: inter-state unregistered only (B2B left out), by state, invoice place of supply'::text);
  PERFORM pg_temp.eq('X by rate', j->'by_rate', '[
    {"rate":0,"taxable":100,"igst":0,"cgst":0,"sgst":0,"bills":1,"returns":0},
    {"rate":5,"taxable":210.10,"igst":0,"cgst":5.26,"sgst":5.25,"bills":2,"returns":0},
    {"rate":12,"taxable":600,"igst":60,"cgst":6,"sgst":6,"bills":2,"returns":0},
    {"rate":18,"taxable":1200,"igst":180,"cgst":18,"sgst":18,"bills":4,"returns":1},
    {"rate":null,"taxable":1200,"igst":180,"cgst":18,"sgst":18,"bills":2,"returns":0}]'::jsonb);
  pass := array_append(pass, 'X by rate: mixed bill split, rows add up to 3.1(a)+(c)'::text);
  PERFORM pg_temp.eq('X counts', j->'counts', '{"bills":13,"bills_read":2,"bills_derived":8,"returns":1,"returns_counted":1,
    "stored_differs_from_lines":0,"cess_not_counted":1,"party_state_not_compared":0}');
  PERFORM pg_temp.eq('X saved tax', j->'saved_tax_no_rate', '{"bills":1,"taxable":200,"tax":36,"igst":0,"cgst":18,"sgst":18}');
  PERFORM pg_temp.eq('X unknown', j->'unknown', '{
    "rate_not_recorded":{"bills":1,"returns":0,"value":100},
    "no_lines_no_tax":{"bills":1,"returns":0,"value":50},
    "gst_above_bill":{"bills":1,"returns":0,"value":50}}');
  PERFORM pg_temp.eq('X no gst shop', j->'no_gst_shop', '{"bills":0,"returns":0,"value":0}');
  pass := array_append(pass, 'X counts: read vs derived, unknowns with value, never 18%'::text);

  -- Taxable + tax add up to the counted bills less the return, to the paisa.
  PERFORM pg_temp.eq('X adds up',
    to_jsonb((j#>>'{section3_1,a,taxable}')::numeric + (j#>>'{section3_1,c,taxable}')::numeric
             + (j#>>'{section3_1,a,igst}')::numeric + (j#>>'{section3_1,a,cgst}')::numeric + (j#>>'{section3_1,a,sgst}')::numeric),
    to_jsonb((100 + 118 + 322 + 10.61 + 1180 + 560 + 236 + 1180 + 118 + 118 - 118)::numeric));
  pass := array_append(pass, 'X: 3.1 equals the bills to the paisa'::text);

  -- -- shop Y: INCLUSIVE ------------------------------------------------
  PERFORM pg_temp.sale(ty, 'G3B-Y1', 118, '[{"rate":18,"qty":1,"price":118}]');
  PERFORM pg_temp.sale(ty, 'G3B-Y2', 100, '[{"rate":5,"qty":1,"price":100}]');
  PERFORM pg_temp.sale(ty, 'G3B-Y3', 80,  '[{"rate":12,"qty":1,"price":50},{"rate":0,"qty":1,"price":30}]');
  PERFORM pg_temp.sale(ty, 'G3B-Y4', 100, '[{"rate":18,"qty":1,"price":60},{"rate":5,"qty":1,"price":40}]');
  PERFORM set_config('request.jwt.claim.sub', uy, true);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', uy, 'role', 'authenticated')::text, true);
  j := public.get_gstr3b_outward(ty, '2026-11-01', '2026-11-30');
  PERFORM pg_temp.eq('Y 3.1a', j#>'{section3_1,a}', '{"taxable":328.82,"igst":0,"cgst":19.59,"sgst":19.59,"cess":0}');
  PERFORM pg_temp.eq('Y 3.1c', j#>'{section3_1,c,taxable}', '30');
  PERFORM pg_temp.eq('Y mode', j->'tax_mode', '"INCLUSIVE"');
  PERFORM pg_temp.eq('Y by rate', j->'by_rate', '[
    {"rate":0,"taxable":30,"igst":0,"cgst":0,"sgst":0,"bills":1,"returns":0},
    {"rate":5,"taxable":133.34,"igst":0,"cgst":3.33,"sgst":3.33,"bills":2,"returns":0},
    {"rate":12,"taxable":44.64,"igst":0,"cgst":2.68,"sgst":2.68,"bills":1,"returns":0},
    {"rate":18,"taxable":150.84,"igst":0,"cgst":13.58,"sgst":13.58,"bills":2,"returns":0}]'::jsonb);
  pass := array_append(pass, 'Y INCLUSIVE: tax taken out of the price, 0% part in (c)'::text);

  -- -- shop Z: NONE -----------------------------------------------------
  PERFORM pg_temp.sale(tz, 'G3B-Z1', 100, '[{"rate":18,"qty":1,"price":100}]');
  PERFORM pg_temp.sale(tz, 'G3B-Z2', 50,  '[{"rate":0,"qty":1,"price":50}]');
  INSERT INTO public.invoices (id, tenant_id, sale_id, invoice_number, grand_total, taxable_amount, cgst_amount, sgst_amount, igst_amount)
  VALUES ('INV-G3B-Z1', tz, 'G3B-Z1', 'G3B/3', 100, 84.75, 7.63, 7.62, 0);
  INSERT INTO public.sales_returns (id, tenant_id, sale_id, total_amount, date, items)
  VALUES ('G3B-ZR1', tz, 'G3B-Z2', 20, '2026-11-21', '[{"name":"Item","quantity":1,"rate":20,"taxRate":0}]');
  INSERT INTO public.sales_return_items (tenant_id, return_id, line_no, product_name, quantity, rate, tax_rate)
  VALUES (tz, 'G3B-ZR1', 1, 'Item', 1, 20, 0);
  PERFORM set_config('request.jwt.claim.sub', uz, true);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', uz, 'role', 'authenticated')::text, true);
  j := public.get_gstr3b_outward(tz, '2026-11-01', '2026-11-30');
  PERFORM pg_temp.eq('Z 3.1a', j#>'{section3_1,a}', '{"taxable":0,"igst":0,"cgst":0,"sgst":0,"cess":0}');
  PERFORM pg_temp.eq('Z 3.1c', j#>'{section3_1,c,taxable}', '0');
  PERFORM pg_temp.eq('Z no gst', j->'no_gst_shop', '{"bills":2,"returns":1,"value":130}');
  PERFORM pg_temp.eq('Z by rate', j->'by_rate', '[]');
  pass := array_append(pass, 'Z NONE: no GST, not even a stray invoice CGST; value net of return on its own'::text);

  -- -- refusals ---------------------------------------------------------
  BEGIN
    j := public.get_gstr3b_outward(tx, '2026-11-01', '2026-11-30');   -- still signed in as Z
    RAISE EXCEPTION 'FAIL another shop: read was allowed';
  EXCEPTION WHEN OTHERS THEN
    v_err := SQLERRM;
    IF v_err <> 'Access denied' THEN RAISE EXCEPTION 'FAIL another shop: %', v_err; END IF;
  END;
  BEGIN
    j := public.get_gstr3b_outward(tz, '2026-11-30', '2026-11-01');
    RAISE EXCEPTION 'FAIL bad period: allowed';
  EXCEPTION WHEN OTHERS THEN
    v_err := SQLERRM;
    IF v_err NOT LIKE 'GSTR3B_PERIOD_INVALID:%' THEN RAISE EXCEPTION 'FAIL bad period: %', v_err; END IF;
  END;
  pass := array_append(pass, 'refused: another shop, a period that ends before it starts'::text);

  IF (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = 'get_gstr3b_outward') <> 1
     OR has_function_privilege('anon', 'public.get_gstr3b_outward(uuid,date,date)', 'EXECUTE')
     OR NOT has_function_privilege('authenticated', 'public.get_gstr3b_outward(uuid,date,date)', 'EXECUTE')
     OR (SELECT provolatile FROM pg_proc WHERE oid = 'public.get_gstr3b_outward(uuid,date,date)'::regprocedure) <> 's' THEN
    RAISE EXCEPTION 'FAIL grants: one signature, STABLE, signed-in only';
  END IF;
  pass := array_append(pass, 'one signature, STABLE, signed-in only'::text);

  RAISE EXCEPTION 'ALL OK (% checks): %', array_length(pass, 1), array_to_string(pass, ' | ');
END
$test$;
