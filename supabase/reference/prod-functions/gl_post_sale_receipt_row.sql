CREATE OR REPLACE FUNCTION public.gl_post_sale_receipt_row(a account_transactions)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_journal_id uuid;
  v_in boolean := upper(COALESCE(a.direction, 'IN')) = 'IN';
BEGIN
  PERFORM public.gl_drop_source_journal(a.tenant_id, 'SALE_RECEIPT', a.id::text);
  IF a.ref_type IS DISTINCT FROM 'SALE' OR COALESCE(a.amount, 0) = 0 THEN
    RETURN;
  END IF;
  INSERT INTO public.gl_journals (tenant_id, date, reference_type, reference_id, description)
  VALUES (a.tenant_id, COALESCE(a.date, CURRENT_DATE), 'SALE_RECEIPT', a.id::text,
          CASE WHEN v_in THEN 'Sale receipt' ELSE 'Sale refund' END)
  RETURNING id INTO v_journal_id;
  INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, debit)
  VALUES (a.tenant_id, v_journal_id, public.gl_account_id(a.tenant_id, CASE WHEN v_in THEN '1000' ELSE '1100' END), a.amount);
  INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, credit)
  VALUES (a.tenant_id, v_journal_id, public.gl_account_id(a.tenant_id, CASE WHEN v_in THEN '1100' ELSE '1000' END), a.amount);
END
$function$
