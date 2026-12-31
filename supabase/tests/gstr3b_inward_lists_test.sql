-- ==============================================================
-- GSTR-3B section 4 reminder lists (20270164)
-- ==============================================================
-- A regular shop in Kerala, November 2026:
--   X1  one line, no GST saved                       -> not recorded
--   X2  GST saved, supplier with GSTIN, no bill no.  -> no bill number
--   X3  GST saved, supplier with no GSTIN            -> not claimable
--   X4  two lines, one with GST and one without      -> not recorded
--   X5  GST saved, bill no., GSTIN                   -> in none of them
-- The lists name exactly those bills and that supplier; the counts beside
-- them are unchanged and agree with the lists.
-- One DO block that always ends in RAISE EXCEPTION.

DO $test$
DECLARE
  t uuid := gen_random_uuid();
  u text := gen_random_uuid()::text;
  j jsonb;
BEGIN
  INSERT INTO public.tenants (id, name) VALUES (t, 'Lists shop');
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (u, 'Owner', t, ARRAY['OWNER']);
  INSERT INTO public.business_profile (id, tenant_id, name, state, tax_mode, timezone, gst_no)
  VALUES ('BP-L', t, 'Lists shop', 'Kerala', 'EXCLUSIVE', 'Asia/Kolkata', '32AAACK1234L1Z5');
  INSERT INTO public.suppliers (id, tenant_id, name, gstin) VALUES
    ('L-S-KL', t, 'Kerala Traders', '32CCCCC2222C1Z5'),
    ('L-S-NO', t, 'Packaging Co', NULL);
  INSERT INTO public.purchases (id, tenant_id, bill_id, bill_no, supplier_id, supplier_name, total_amount, date, payment_type,
                                tax_rate, taxable_amount, cgst_amount, sgst_amount, igst_amount, itc_eligible) VALUES
    ('L-1', t, 'X1', 'B-1', 'L-S-KL', 'Kerala Traders', 1000, '2026-11-03', 'CASH', NULL, NULL, NULL, NULL, NULL, NULL),
    ('L-2', t, 'X2', NULL,  'L-S-KL', 'Kerala Traders', 1180, '2026-11-04', 'CASH', 18, 1000, 90, 90, 0, true),
    ('L-3', t, 'X3', 'B-3', 'L-S-NO', 'Old name',       1180, '2026-11-05', 'CASH', 18, 1000, 90, 90, 0, false),
    ('L-4', t, 'X4', 'B-4', 'L-S-KL', 'Kerala Traders', 1050, '2026-11-06', 'CASH',  5, 1000, 25, 25, 0, true),
    ('L-5', t, 'X4', 'B-4', 'L-S-KL', 'Kerala Traders',  500, '2026-11-06', 'CASH', NULL, NULL, NULL, NULL, NULL, NULL),
    ('L-6', t, 'X5', 'B-6', 'L-S-KL', 'Kerala Traders', 1180, '2026-11-07', 'CASH', 18, 1000, 90, 90, 0, true);

  PERFORM set_config('request.jwt.claim.sub', u, true);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', u, 'role', 'authenticated')::text, true);
  j := public.get_gstr3b_inward(t, '2026-11-01', '2026-11-30');

  IF (SELECT jsonb_agg(x ORDER BY x) FROM jsonb_array_elements_text(j #> '{not_recorded,bill_keys}') x) <> '["X1", "X4"]'::jsonb
     OR (j #>> '{not_recorded,bills}')::int <> 2 THEN
    RAISE EXCEPTION 'FAIL not_recorded: %', j -> 'not_recorded';
  END IF;
  IF j #> '{no_bill_no,bill_keys}' <> '["X2"]'::jsonb OR (j #>> '{no_bill_no,bills}')::int <> 1 THEN
    RAISE EXCEPTION 'FAIL no_bill_no: %', j -> 'no_bill_no';
  END IF;
  -- The supplier's current name, not the one saved on the line.
  IF j #> '{no_gstin,suppliers}' <> '[{"id": "L-S-NO", "name": "Packaging Co", "bills": 1, "tax": 180.00}]'::jsonb
     OR (j #>> '{no_gstin,bills}')::int <> 1 OR (j #>> '{no_gstin,tax}')::numeric <> 180 THEN
    RAISE EXCEPTION 'FAIL no_gstin: %', j -> 'no_gstin';
  END IF;
  -- An empty month gives empty lists, never NULL.
  j := public.get_gstr3b_inward(t, '2026-09-01', '2026-09-30');
  IF j #> '{not_recorded,bill_keys}' <> '[]'::jsonb OR j #> '{no_bill_no,bill_keys}' <> '[]'::jsonb
     OR j #> '{no_gstin,suppliers}' <> '[]'::jsonb THEN
    RAISE EXCEPTION 'FAIL empty month: %', j;
  END IF;

  RAISE EXCEPTION 'ALL OK';
END
$test$;
