CREATE OR REPLACE FUNCTION public.gl_post_supplier_payment_row(p supplier_payments)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- credit_note_offset_moves_no_cash (20270111)
DECLARE
  v_journal_id uuid;
BEGIN
  PERFORM public.gl_drop_source_journal(p.tenant_id, 'SUPPLIER_PAYMENT', p.id::text);
  IF p.deleted_at IS NOT NULL OR COALESCE(p.amount, 0) = 0 THEN
    RETURN;
  END IF;
  INSERT INTO public.gl_journals (tenant_id, date, reference_type, reference_id, description)
  VALUES (p.tenant_id, COALESCE(p.date, p.created_at::date, CURRENT_DATE),
          'SUPPLIER_PAYMENT', p.id::text, 'Supplier payment')
  RETURNING id INTO v_journal_id;
  INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, debit)
  VALUES (p.tenant_id, v_journal_id, public.gl_account_id(p.tenant_id, '2000'), p.amount);
  -- A credit-note offset pays the bill with goods sent back: the payable goes
  -- down against Inventory, not Cash.
  INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, credit)
  VALUES (p.tenant_id, v_journal_id,
          public.gl_account_id(p.tenant_id,
            CASE WHEN UPPER(COALESCE(p.payment_method, '')) = 'CREDIT_NOTE' THEN '1200' ELSE '1000' END),
          p.amount);
END
$function$
