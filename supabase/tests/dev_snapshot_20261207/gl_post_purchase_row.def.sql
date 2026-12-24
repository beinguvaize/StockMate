CREATE OR REPLACE FUNCTION public.gl_post_purchase_row(p purchases)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_total      numeric := COALESCE(p.total_amount, 0);
  v_owed       numeric := COALESCE(p.amount_owed, p.total_amount, 0);
  v_gst        numeric;
  v_gst_acc    uuid;
  v_journal_id uuid;
  v_cash       numeric;
BEGIN
  PERFORM public.gl_drop_source_journal(p.tenant_id, 'PURCHASE', p.id::text);
  IF p.deleted_at IS NOT NULL OR v_owed = 0 THEN
    RETURN;
  END IF;
  v_gst := CASE WHEN v_owed - v_total > 0.005 THEN v_owed - v_total ELSE 0 END;

  INSERT INTO public.gl_journals (tenant_id, date, reference_type, reference_id, description)
  VALUES (p.tenant_id, public.gl_txn_date(p.date, COALESCE(p.created_at::date, CURRENT_DATE)),
          'PURCHASE', p.id::text, 'Stock purchase')
  RETURNING id INTO v_journal_id;
  INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, debit)
  VALUES (p.tenant_id, v_journal_id, public.gl_account_id(p.tenant_id, '1200'), v_total);

  IF v_gst > 0 THEN
    -- Input GST: credit due to the shop. A chart without 1400 (a shop
    -- restored from an older backup, or one this migration missed) gets it
    -- here rather than losing the line.
    v_gst_acc := public.gl_account_id(p.tenant_id, '1400');
    IF v_gst_acc IS NULL THEN
      INSERT INTO public.gl_accounts (tenant_id, code, name, type, category, normal_balance)
      VALUES (p.tenant_id, '1400', 'Input GST (ITC)', 'ASSET'::public.account_type, 'Current Assets',
              'DEBIT'::public.normal_balance)
      ON CONFLICT (tenant_id, code) DO NOTHING;
      v_gst_acc := public.gl_account_id(p.tenant_id, '1400');
    END IF;
    INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, debit)
    VALUES (p.tenant_id, v_journal_id, v_gst_acc, v_gst);
  END IF;

  -- The credit side. A credit bill owes it all (Cr 2000); money paid with
  -- it is a supplier payment that clears 2000 on its own journal. A paid-now
  -- bill pays from cash what its own cash OUT pays (purchase_cash_at_bill):
  -- all of it, or, where supplier payments against the line carry the money
  -- (a credit bill switched to paid-now pays the rest as <line>-REST), only
  -- what they do not; their share is payable that those payments clear.
  IF public.gl_is_credit_purchase(p.payment_type) THEN
    v_cash := 0;
  ELSE
    v_cash := LEAST(v_owed, public.purchase_cash_at_bill(p.tenant_id, p.id::text, v_owed));
  END IF;
  IF v_cash > 0 THEN
    INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, credit)
    VALUES (p.tenant_id, v_journal_id, public.gl_account_id(p.tenant_id, '1000'), v_cash);
  END IF;
  IF v_owed - v_cash > 0 THEN
    INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, credit)
    VALUES (p.tenant_id, v_journal_id, public.gl_account_id(p.tenant_id, '2000'), v_owed - v_cash);
  END IF;
END
$function$
