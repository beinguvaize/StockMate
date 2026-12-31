CREATE OR REPLACE FUNCTION public.gl_post_purchase_row(p purchases)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- purchase_posts_what_was_paid (20270108)
-- input_gst_receivable_account (20270165)
DECLARE
  v_total numeric := COALESCE(p.total_amount, 0);
  v_journal_id uuid;
  v_paid numeric;
  v_itc numeric := 0;
  v_input_gst uuid;
BEGIN
  PERFORM public.gl_drop_source_journal(p.tenant_id, 'PURCHASE', p.id::text);
  IF p.deleted_at IS NOT NULL OR v_total = 0 THEN
    RETURN;
  END IF;
  -- Claimable GST goes to 1250 Input GST Receivable, not Inventory: the
  -- amount purchase_line_input_gst gives, the same rule that costs the stock
  -- before GST (20270163). Everything else posts the whole total to
  -- Inventory, as before.
  v_itc := public.purchase_line_input_gst(p);
  IF v_itc > 0 THEN
    v_input_gst := public.gl_input_gst_account(p.tenant_id);
  END IF;
  INSERT INTO public.gl_journals (tenant_id, date, reference_type, reference_id, description)
  VALUES (p.tenant_id, public.gl_txn_date(p.date, COALESCE(p.created_at::date, CURRENT_DATE)),
          'PURCHASE', p.id::text, 'Stock purchase')
  RETURNING id INTO v_journal_id;
  INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, debit)
  VALUES (p.tenant_id, v_journal_id, public.gl_account_id(p.tenant_id, '1200'), v_total - v_itc);
  IF v_itc > 0 THEN
    INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, debit)
    VALUES (p.tenant_id, v_journal_id, v_input_gst, v_itc);
  END IF;
  IF v_total < 0 THEN
    -- A negative line: as before, one credit line.
    INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, credit)
    VALUES (p.tenant_id, v_journal_id,
            public.gl_account_id(p.tenant_id, CASE WHEN public.gl_is_credit_purchase(p.payment_type) THEN '2000' ELSE '1000' END),
            v_total);
    RETURN;
  END IF;
  -- Cash for what was paid at the counter (the same figure the cash book
  -- posts), Payables for the rest. Later payments post Dr 2000 / Cr 1000 on
  -- their own journal (gl_post_supplier_payment_row).
  v_paid := public.purchase_paid_at_counter(p.tenant_id, p.id, p.total_amount, p.paid_amount, p.payment_type);
  IF v_paid > 0 THEN
    INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, credit)
    VALUES (p.tenant_id, v_journal_id, public.gl_account_id(p.tenant_id, '1000'), v_paid);
  END IF;
  IF v_total - v_paid > 0 THEN
    INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, credit)
    VALUES (p.tenant_id, v_journal_id, public.gl_account_id(p.tenant_id, '2000'), v_total - v_paid);
  END IF;
END
$function$
