-- Purchase journals after 20270165. Rows go in directly with paid_amount
-- set as process_purchase sets it (production's column is NOT NULL DEFAULT 0). Ends with RAISE 'ALL OK', which rolls
-- the test back. Run by purchase_gst_local.sh after gl_input_gst_before.sql.

DO $test$
DECLARE
  r uuid := 'a1000000-0000-0000-0000-000000000001';  -- REGULAR shop
  c uuid := 'a1000000-0000-0000-0000-000000000002';  -- composition shop
  n uuid := 'a1000000-0000-0000-0000-000000000003';  -- shop made after 20270165
  pass int := 0;
  v numeric;
BEGIN
  -- 1. Every shop has 1250; a new shop gets it from the seed.
  IF public.gl_account_id(r, '1250') IS NULL OR public.gl_account_id(c, '1250') IS NULL THEN
    RAISE EXCEPTION '1: existing shops have no 1250';
  END IF;
  INSERT INTO public.tenants (id, name) VALUES (n, 'gl new');
  IF (SELECT count(*) FROM public.gl_accounts WHERE tenant_id = n) <> 16
     OR NOT EXISTS (SELECT 1 FROM public.gl_accounts WHERE tenant_id = n AND code = '1250'
                     AND name = 'Input GST Receivable' AND type = 'ASSET' AND normal_balance = 'DEBIT') THEN
    RAISE EXCEPTION '1: a new shop does not get 1250';
  END IF;
  pass := pass + 1;

  -- 2. Journals posted before 20270165 are left alone (no back-fill).
  IF public.t_gl('glb-claim', '1200') <> 1050 OR public.t_gl('glb-claim', '1250') <> 0
     OR public.t_gl('glb-old', '1200') <> 945 THEN
    RAISE EXCEPTION '2: an old journal changed';
  END IF;
  pass := pass + 1;

  -- 3. REGULAR, GST on top (exclusive), credit: Dr 1200 1000, Dr 1250 50, Cr 2000 1050.
  INSERT INTO public.purchases (id, tenant_id, total_amount, date, payment_type, quantity, taxable_amount, tax_rate,
                                cgst_amount, sgst_amount, igst_amount, itc_eligible, prices_include_gst)
  VALUES ('gl-ex', r, 1050, '2026-12-02', 'CREDIT', 10, 1000, 5, 25, 25, 0, true, false);
  IF (public.t_gl('gl-ex', '1200'), public.t_gl('gl-ex', '1250'), public.t_gl('gl-ex', '2000'))
     IS DISTINCT FROM (1000::numeric, 50::numeric, -1050::numeric) THEN
    RAISE EXCEPTION '3: exclusive got 1200 % / 1250 % / 2000 %',
      public.t_gl('gl-ex', '1200'), public.t_gl('gl-ex', '1250'), public.t_gl('gl-ex', '2000');
  END IF;
  pass := pass + 1;

  -- 4. REGULAR, price includes GST, cash paid part: Dr 1200 1000, Dr 1250 50, Cr 1000 500, Cr 2000 550.
  INSERT INTO public.purchases (id, tenant_id, total_amount, date, payment_type, paid_amount, quantity, taxable_amount,
                                tax_rate, cgst_amount, sgst_amount, igst_amount, itc_eligible, prices_include_gst)
  VALUES ('gl-in', r, 1050, '2026-12-02', 'CASH', 500, 10, 1000, 5, 25, 25, 0, true, true);
  IF (public.t_gl('gl-in', '1200'), public.t_gl('gl-in', '1250'), public.t_gl('gl-in', '1000'), public.t_gl('gl-in', '2000'))
     IS DISTINCT FROM (1000::numeric, 50::numeric, -500::numeric, -550::numeric) THEN
    RAISE EXCEPTION '4: inclusive got 1200 % / 1250 % / 1000 % / 2000 %',
      public.t_gl('gl-in', '1200'), public.t_gl('gl-in', '1250'), public.t_gl('gl-in', '1000'), public.t_gl('gl-in', '2000');
  END IF;
  pass := pass + 1;

  -- 5. Inter-state (IGST) with a 60 paise round-off: round-off stays in 1200.
  INSERT INTO public.purchases (id, tenant_id, total_amount, date, payment_type, quantity, taxable_amount, tax_rate,
                                cgst_amount, sgst_amount, igst_amount, itc_eligible, prices_include_gst, round_off)
  VALUES ('gl-igst', r, 1180.60, '2026-12-02', 'CREDIT', 4, 1000, 18, 0, 0, 180, true, false, 0.60);
  IF (public.t_gl('gl-igst', '1200'), public.t_gl('gl-igst', '1250'), public.t_gl('gl-igst', '2000'))
     IS DISTINCT FROM (1000.60::numeric, 180::numeric, -1180.60::numeric) THEN
    RAISE EXCEPTION '5: igst got 1200 % / 1250 %', public.t_gl('gl-igst', '1200'), public.t_gl('gl-igst', '1250');
  END IF;
  pass := pass + 1;

  -- 6. Not claimable stays in 1200: supplier without GSTIN (verdict false),
  --    composition shop (verdict false), old-meaning line (basis NULL).
  INSERT INTO public.purchases (id, tenant_id, total_amount, date, payment_type, quantity, taxable_amount, tax_rate,
                                cgst_amount, sgst_amount, igst_amount, itc_eligible, prices_include_gst) VALUES
    ('gl-nogstin', r, 1050, '2026-12-02', 'CREDIT', 10, 1000, 5, 25, 25, 0, false, false),
    ('gl-comp',    c, 1050, '2026-12-02', 'CREDIT', 10, 1000, 5, 25, 25, 0, false, true),
    ('gl-oldmean', r, 1050, '2026-12-02', 'CREDIT', 10, 1000, 5, 25, 25, 0, true,  NULL),
    ('gl-notax',   r, 800,  '2026-12-02', 'CREDIT', 10, NULL, NULL, NULL, NULL, NULL, NULL, true);
  IF public.t_gl('gl-nogstin', '1200') <> 1050 OR public.t_gl('gl-comp', '1200') <> 1050
     OR public.t_gl('gl-oldmean', '1200') <> 1050 OR public.t_gl('gl-notax', '1200') <> 800
     OR public.t_gl('gl-nogstin', '1250') + public.t_gl('gl-comp', '1250') + public.t_gl('gl-oldmean', '1250')
        + public.t_gl('gl-notax', '1250') <> 0 THEN
    RAISE EXCEPTION '6: a non-claimable line used 1250';
  END IF;
  pass := pass + 1;

  -- 7. GST added later, total unchanged (Rs 9,450 for 20 bags, 5% inside):
  --    now re-posts, Dr 1200 9000, Dr 1250 450, Cr 2000 9450.
  UPDATE public.purchases SET taxable_amount = 9000, tax_rate = 5, cgst_amount = 225, sgst_amount = 225,
         igst_amount = 0, itc_eligible = true WHERE id = 'glb-later';
  IF (public.t_gl('glb-later', '1200'), public.t_gl('glb-later', '1250'), public.t_gl('glb-later', '2000'))
     IS DISTINCT FROM (9000::numeric, 450::numeric, -9450::numeric) THEN
    RAISE EXCEPTION '7: GST added later got 1200 % / 1250 %', public.t_gl('glb-later', '1200'), public.t_gl('glb-later', '1250');
  END IF;
  --    ...and an old-meaning line edited later still posts as before.
  UPDATE public.purchases SET total_amount = 1000 WHERE id = 'glb-old';
  IF public.t_gl('glb-old', '1200') <> 1000 OR public.t_gl('glb-old', '1250') <> 0 THEN
    RAISE EXCEPTION '7: old-meaning line edited later used 1250';
  END IF;
  --    ...and a pre-20270165 claimable line re-posts with the split once edited.
  UPDATE public.purchases SET date = '2026-12-03' WHERE id = 'glb-claim';
  IF public.t_gl('glb-claim', '1200') <> 1000 OR public.t_gl('glb-claim', '1250') <> 50 THEN
    RAISE EXCEPTION '7: edited claimable line did not split';
  END IF;
  pass := pass + 1;

  -- 8. Cancel (soft delete) drops the journal, 1250 included.
  UPDATE public.purchases SET deleted_at = now() WHERE id = 'gl-ex';
  IF EXISTS (SELECT 1 FROM public.gl_journals WHERE reference_type = 'PURCHASE' AND reference_id = 'gl-ex') THEN
    RAISE EXCEPTION '8: cancelled line still has a journal';
  END IF;
  pass := pass + 1;

  -- 9. A shop whose chart lacks 1250 gets it on first use.
  DELETE FROM public.gl_accounts WHERE tenant_id = n AND code = '1250';
  INSERT INTO public.purchases (id, tenant_id, total_amount, date, payment_type, paid_amount, quantity, taxable_amount,
                                tax_rate, cgst_amount, sgst_amount, igst_amount, itc_eligible, prices_include_gst)
  VALUES ('gl-prov', n, 112, '2026-12-02', 'CASH', 112, 1, 100, 12, 6, 6, 0, true, false);
  IF public.gl_account_id(n, '1250') IS NULL OR public.t_gl('gl-prov', '1250') <> 12 OR public.t_gl('gl-prov', '1200') <> 100 THEN
    RAISE EXCEPTION '9: 1250 not provisioned on first use';
  END IF;
  pass := pass + 1;

  -- 10. A restore stands the trigger aside.
  PERFORM set_config('app.restoring', 'on', true);
  INSERT INTO public.purchases (id, tenant_id, total_amount, date, payment_type, quantity, taxable_amount, tax_rate,
                                cgst_amount, sgst_amount, igst_amount, itc_eligible, prices_include_gst)
  VALUES ('gl-restore', r, 1050, '2026-12-02', 'CREDIT', 10, 1000, 5, 25, 25, 0, true, false);
  PERFORM set_config('app.restoring', '', true);
  IF EXISTS (SELECT 1 FROM public.gl_journals WHERE reference_id = 'gl-restore') THEN
    RAISE EXCEPTION '10: posted during a restore';
  END IF;
  pass := pass + 1;

  -- 11. Every journal balances; 1250 holds exactly the claimable GST on
  --     new-meaning lines; Inventory + 1250 = what was bought.
  IF EXISTS (SELECT 1 FROM public.gl_lines GROUP BY journal_id HAVING SUM(debit) <> SUM(credit)) THEN
    RAISE EXCEPTION '11: a journal does not balance';
  END IF;
  SELECT COALESCE(SUM(l.debit - l.credit), 0) INTO v FROM public.gl_lines l JOIN public.gl_accounts a ON a.id = l.account_id
   WHERE a.code = '1250';
  IF v <> (SELECT SUM(ROUND(COALESCE(cgst_amount,0) + COALESCE(sgst_amount,0) + COALESCE(igst_amount,0), 2))
             FROM public.purchases p WHERE p.deleted_at IS NULL AND p.itc_eligible IS TRUE
              AND p.prices_include_gst IS NOT NULL AND p.total_amount > 0
              AND EXISTS (SELECT 1 FROM public.gl_journals j WHERE j.reference_id = p.id)) THEN
    RAISE EXCEPTION '11: 1250 balance % does not equal claimable GST', v;
  END IF;
  SELECT COALESCE(SUM(l.debit - l.credit), 0) INTO v FROM public.gl_lines l JOIN public.gl_accounts a ON a.id = l.account_id
   WHERE a.code IN ('1200', '1250');
  IF v <> (SELECT SUM(total_amount) FROM public.purchases p WHERE p.deleted_at IS NULL
            AND EXISTS (SELECT 1 FROM public.gl_journals j WHERE j.reference_id = p.id)) THEN
    RAISE EXCEPTION '11: Inventory + Input GST % is not what was bought', v;
  END IF;
  pass := pass + 1;

  RAISE EXCEPTION 'ALL OK (% groups)', pass;
END
$test$;
