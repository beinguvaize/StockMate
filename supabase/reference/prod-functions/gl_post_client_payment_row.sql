CREATE OR REPLACE FUNCTION public.gl_post_client_payment_row(p client_payments)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_journal_id uuid;
BEGIN
  PERFORM public.gl_drop_source_journal(p.tenant_id, 'PAYMENT', p.id::text);
  IF p.deleted_at IS NOT NULL OR COALESCE(p.amount, 0) = 0 THEN
    RETURN;
  END IF;
  INSERT INTO public.gl_journals (tenant_id, date, reference_type, reference_id, description)
  VALUES (p.tenant_id, public.gl_txn_date(p.date, COALESCE(p.created_at::date, CURRENT_DATE)),
          'PAYMENT', p.id::text, 'Client payment received')
  RETURNING id INTO v_journal_id;
  INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, debit)
  VALUES (p.tenant_id, v_journal_id, public.gl_account_id(p.tenant_id, '1000'), p.amount);
  INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, credit)
  VALUES (p.tenant_id, v_journal_id, public.gl_account_id(p.tenant_id, '1100'), p.amount);
END
$function$
