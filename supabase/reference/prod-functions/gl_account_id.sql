CREATE OR REPLACE FUNCTION public.gl_account_id(p_tenant_id uuid, p_code text)
 RETURNS uuid
 LANGUAGE sql
 STABLE
AS $function$
  SELECT id FROM public.gl_accounts WHERE tenant_id = p_tenant_id AND code = p_code LIMIT 1;
$function$
