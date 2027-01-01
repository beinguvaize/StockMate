CREATE OR REPLACE FUNCTION public.day_book_drawer(p_tenant_id uuid)
 RETURNS text
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  SELECT id FROM public.accounts
   WHERE tenant_id = p_tenant_id AND deleted_at IS NULL AND upper(type) = 'CASH'
   ORDER BY is_default DESC, created_at, id LIMIT 1;
$function$
