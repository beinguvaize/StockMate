CREATE OR REPLACE FUNCTION public.gl_post_sale_row(s sales)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_total numeric := COALESCE(s."totalAmount", 0);
  v_cogs  numeric := COALESCE(s."totalCogs", 0);
  v_tax_mode text;
  v_gst  numeric;
  v_journal_id uuid;
BEGIN
  PERFORM public.gl_drop_source_journal(s.tenant_id, 'SALE', s.id::text);
  IF s.deleted_at IS NOT NULL OR s.voided_at IS NOT NULL
     OR upper(COALESCE(s.status, ''))           IN ('VOIDED','VOID','CANCELLED','FAILED','REFUNDED')
     OR upper(COALESCE(s."paymentStatus", ''))  IN ('VOIDED','VOID','CANCELLED','FAILED','REFUNDED')
     OR v_total = 0 THEN
    RETURN;
  END IF;
  SELECT COALESCE(bp.tax_mode, 'EXCLUSIVE') INTO v_tax_mode
    FROM public.business_profile bp WHERE bp.tenant_id = s.tenant_id;
  v_gst := public.sale_gst_amount(s.id, v_tax_mode, v_total);
  INSERT INTO public.gl_journals (tenant_id, date, reference_type, reference_id, description)
  VALUES (s.tenant_id, public.gl_txn_date(s.date), 'SALE', s.id::text, 'Sale posting')
  RETURNING id INTO v_journal_id;
  INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, credit)
  VALUES (s.tenant_id, v_journal_id, public.gl_account_id(s.tenant_id, '4000'), v_total - v_gst);
  IF v_gst > 0 THEN
    INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, credit)
    VALUES (s.tenant_id, v_journal_id, public.gl_account_id(s.tenant_id, '2200'), v_gst);
  END IF;
  INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, debit)
  VALUES (s.tenant_id, v_journal_id, public.gl_account_id(s.tenant_id, '1100'), v_total);
  IF v_cogs > 0 THEN
    INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, debit)
    VALUES (s.tenant_id, v_journal_id, public.gl_account_id(s.tenant_id, '5000'), v_cogs);
    INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, credit)
    VALUES (s.tenant_id, v_journal_id, public.gl_account_id(s.tenant_id, '1200'), v_cogs);
  END IF;
END
$function$
