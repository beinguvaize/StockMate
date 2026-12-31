CREATE OR REPLACE FUNCTION public.gl_post_sales_return_row(r sales_returns)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_total numeric; v_journal_id uuid;
  v_tax_mode text; v_gst numeric := 0; v_cogs numeric := 0; v_net numeric;
  v_credit_acct text; v_date date;
BEGIN
  PERFORM public.gl_drop_source_journal(r.tenant_id, 'SALE_RETURN', r.id::text);

  -- 20270167: the bill was voided, so its return is out of the books with it
  -- (gl_post_sale_row dropped the bill's own journal). An unvoid re-posts it.
  IF r.sale_id IS NOT NULL AND public.sale_void_for_books(r.tenant_id, r.sale_id) THEN
    RETURN;
  END IF;

  v_total := COALESCE(r.total_amount, 0);
  IF v_total = 0 THEN RETURN; END IF;

  BEGIN
    v_date := COALESCE(r.date::date, CURRENT_DATE);
  EXCEPTION WHEN OTHERS THEN
    v_date := CURRENT_DATE;
  END;

  SELECT COALESCE(bp.tax_mode, 'EXCLUSIVE') INTO v_tax_mode
    FROM public.business_profile bp WHERE bp.tenant_id = r.tenant_id;

  v_gst := public.sales_return_gst_amount(r.id, r.tenant_id, v_tax_mode, v_total);

  -- The cost is READ, never recomputed. cost_price was recorded at the moment
  -- of return precisely so it cannot drift away from what the P&L reports.
  SELECT COALESCE(SUM(si.quantity * COALESCE(si.cost_price, 0)), 0)
    INTO v_cogs
    FROM public.sales_return_items si
   WHERE si.return_id = r.id AND si.deleted_at IS NULL;
  v_cogs := ROUND(v_cogs, 2);

  v_net := v_total - v_gst;

  v_credit_acct := CASE WHEN r.client_id IS NOT NULL AND r.client_id <> '' THEN '1100' ELSE '1000' END;

  INSERT INTO public.gl_journals (tenant_id, date, reference_type, reference_id, description)
  VALUES (r.tenant_id, v_date, 'SALE_RETURN', r.id::text, 'Sales return posting') RETURNING id INTO v_journal_id;

  INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, debit)
  VALUES (r.tenant_id, v_journal_id, public.gl_account_id(r.tenant_id,'4000'), v_net);
  IF v_gst > 0 THEN
    INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, debit)
    VALUES (r.tenant_id, v_journal_id, public.gl_account_id(r.tenant_id,'2200'), v_gst);
  END IF;
  INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, credit)
  VALUES (r.tenant_id, v_journal_id, public.gl_account_id(r.tenant_id, v_credit_acct), v_total);
  IF v_cogs > 0 THEN
    INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, debit)
    VALUES (r.tenant_id, v_journal_id, public.gl_account_id(r.tenant_id,'1200'), v_cogs);
    INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, credit)
    VALUES (r.tenant_id, v_journal_id, public.gl_account_id(r.tenant_id,'5000'), v_cogs);
  END IF;
END;
$function$
