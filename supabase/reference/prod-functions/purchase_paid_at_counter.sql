CREATE OR REPLACE FUNCTION public.purchase_paid_at_counter(p_tenant_id uuid, p_purchase_id text, p_total numeric, p_paid numeric, p_payment_type text)
 RETURNS numeric
 LANGUAGE sql
 STABLE
 SET search_path TO 'public'
AS $function$
  SELECT GREATEST(0,
           LEAST(COALESCE(p_total, 0),
                 COALESCE(p_paid,
                          CASE WHEN UPPER(COALESCE(p_payment_type, 'CASH')) IN ('CREDIT', 'UDHAAR', 'POST-CAPITAL')
                               THEN 0 ELSE COALESCE(p_total, 0) END))
           - COALESCE((SELECT SUM(sp.amount) FROM public.supplier_payments sp
                        WHERE sp.tenant_id = p_tenant_id AND sp.purchase_id = p_purchase_id
                          AND sp.deleted_at IS NULL), 0))
$function$
