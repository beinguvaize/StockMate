CREATE OR REPLACE FUNCTION public.gl_input_gst_account(p_tenant_id uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- input_gst_receivable_account (20270165)
DECLARE v_id uuid;
BEGIN
  v_id := public.gl_account_id(p_tenant_id, '1250');
  IF v_id IS NULL THEN
    INSERT INTO public.gl_accounts (tenant_id, code, name, type, category, normal_balance)
    VALUES (p_tenant_id, '1250', 'Input GST Receivable', 'ASSET', 'Current Assets', 'DEBIT')
    ON CONFLICT (tenant_id, code) DO NOTHING;
    v_id := public.gl_account_id(p_tenant_id, '1250');
  END IF;
  RETURN v_id;
END
$function$
