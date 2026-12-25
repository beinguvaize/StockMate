CREATE OR REPLACE FUNCTION public.current_tenant_id()
 RETURNS uuid
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  SELECT tenant_id FROM public.users WHERE id = (auth.uid())::text AND deleted_at IS NULL AND upper(regexp_replace(coalesce(status, ''), '\s', '', 'g')) <> 'INACTIVE' /* off login (20270212) */ LIMIT 1;
$function$
