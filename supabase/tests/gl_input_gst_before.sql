-- Purchase journals through TODAY's GL functions (production's
-- gl_post_purchase_row / gl_post_purchases), after 20270163, before 20270165.
-- Kept (committed) so gl_input_gst_test.sql can check 20270165 leaves them
-- alone. Run by purchase_gst_local.sh.

INSERT INTO public.tenants (id, name) VALUES
  ('a1000000-0000-0000-0000-000000000001', 'gl regular'),
  ('a1000000-0000-0000-0000-000000000002', 'gl composition');

CREATE FUNCTION public.t_gl(p_purchase text, p_code text) RETURNS numeric LANGUAGE sql AS $$
  SELECT COALESCE(SUM(l.debit - l.credit), 0)
    FROM public.gl_lines l JOIN public.gl_journals j ON j.id = l.journal_id
    JOIN public.gl_accounts a ON a.id = l.account_id
   WHERE j.reference_type = 'PURCHASE' AND j.reference_id = p_purchase AND a.code = p_code
$$;

DO $before$
DECLARE r uuid := 'a1000000-0000-0000-0000-000000000001';
BEGIN
  -- Every new shop gets today's 15 accounts, no 1250.
  IF (SELECT count(*) FROM public.gl_accounts WHERE tenant_id = r) <> 15
     OR public.gl_account_id(r, '1250') IS NOT NULL THEN
    RAISE EXCEPTION 'before: chart is not today''s 15 accounts';
  END IF;

  -- A REGULAR shop's claimable line, saved the 20270163 way (total holds GST).
  INSERT INTO public.purchases (id, tenant_id, total_amount, date, payment_type, quantity, taxable_amount, tax_rate,
                                cgst_amount, sgst_amount, igst_amount, itc_eligible, prices_include_gst)
  VALUES ('glb-claim', r, 1050, '2026-12-01', 'CREDIT', 10, 1000, 5, 25, 25, 0, true, false);
  IF public.t_gl('glb-claim', '1200') <> 1050 OR public.t_gl('glb-claim', '2000') <> -1050 THEN
    RAISE EXCEPTION 'before: claimable line should be Dr 1200 1050 / Cr 2000 1050, got % / %',
      public.t_gl('glb-claim', '1200'), public.t_gl('glb-claim', '2000');
  END IF;

  -- A line saved before 20270163 (prices_include_gst NULL), cash.
  INSERT INTO public.purchases (id, tenant_id, total_amount, date, payment_type, paid_amount, quantity, taxable_amount,
                                tax_rate, cgst_amount, sgst_amount, igst_amount, itc_eligible)
  VALUES ('glb-old', r, 945, '2026-11-01', 'CASH', 945, 20, 900, 5, 22.5, 22.5, 0, true);
  IF public.t_gl('glb-old', '1200') <> 945 OR public.t_gl('glb-old', '1000') <> -945 THEN
    RAISE EXCEPTION 'before: old line should be Dr 1200 945 / Cr 1000 945';
  END IF;

  -- Saved without GST; GST added later with the total unchanged: today this
  -- does NOT re-post (the trigger only looks at total, date, payment type).
  INSERT INTO public.purchases (id, tenant_id, total_amount, date, payment_type, quantity, prices_include_gst)
  VALUES ('glb-later', r, 9450, '2026-11-15', 'CREDIT', 20, true);
  UPDATE public.purchases SET taxable_amount = 9000, tax_rate = 5, cgst_amount = 225, sgst_amount = 225,
         igst_amount = 0, itc_eligible = true WHERE id = 'glb-later';
  IF public.t_gl('glb-later', '1200') <> 9450 THEN
    RAISE EXCEPTION 'before: GST added later should leave Dr 1200 9450 (no re-post), got %', public.t_gl('glb-later', '1200');
  END IF;
  -- Put it back to no GST so the after test can add it again.
  UPDATE public.purchases SET taxable_amount = NULL, tax_rate = NULL, cgst_amount = NULL, sgst_amount = NULL,
         igst_amount = NULL, itc_eligible = NULL WHERE id = 'glb-later';
END
$before$;
