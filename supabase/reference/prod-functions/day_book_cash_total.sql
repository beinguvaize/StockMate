CREATE OR REPLACE FUNCTION public.day_book_cash_total(p_tenant_id uuid, p_from date, p_to date, p_location_id uuid, p_account_id text)
 RETURNS numeric
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  SELECT COALESCE(sum(CASE WHEN upper(t.direction) = 'IN' THEN t.amount ELSE -t.amount END), 0)
    FROM public.account_transactions t
   WHERE t.tenant_id = p_tenant_id AND t.date BETWEEN COALESCE(p_from, p_to - 366) AND p_to
     AND CASE
           WHEN t.ref_type IN ('TRANSFER', 'LOAN_EMI', 'MANUAL') THEN t.account_id = p_account_id
           WHEN t.ref_type = 'STAFF_ADVANCE' THEN t.account_id = p_account_id
             AND upper(COALESCE(t.mode, '')) NOT IN ('BANK', 'UPI', 'TRANSFER', 'NEFT', 'RTGS', 'CARD', 'CHEQUE')
           WHEN t.ref_type IN ('SALE', 'PAYMENT', 'CLIENT_REFUND', 'PURCHASE', 'SUPPLIER_PAYMENT', 'EXPENSE')
             THEN upper(COALESCE(t.mode, 'CASH')) = 'CASH'
           ELSE false
         END
     AND (p_location_id = '00000000-0000-0000-0000-000000000000'
          OR CASE t.ref_type
               WHEN 'SALE' THEN t.location_id = p_location_id
               WHEN 'EXPENSE' THEN EXISTS (SELECT 1 FROM public.expenses e
                      WHERE e.id = t.ref_id AND e.tenant_id = p_tenant_id AND e.location_id = p_location_id)
               ELSE true
             END);
$function$
