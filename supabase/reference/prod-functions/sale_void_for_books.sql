CREATE OR REPLACE FUNCTION public.sale_void_for_books(p_tenant_id uuid, p_sale_id text)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO 'public'
AS $function$
  -- Same set as gl_post_sale_row and get_pl_ranged's sales CTE. Keep them the same.
  SELECT EXISTS (
    SELECT 1 FROM public.sales s
     WHERE s.tenant_id = p_tenant_id AND s.id = p_sale_id
       AND (s.voided_at IS NOT NULL
            OR upper(COALESCE(s.status, ''))          IN ('VOIDED','VOID','CANCELLED','FAILED','REFUNDED')
            OR upper(COALESCE(s."paymentStatus", '')) IN ('VOIDED','VOID','CANCELLED','FAILED','REFUNDED')))
$function$
