CREATE OR REPLACE FUNCTION public.gl_drop_source_journal(p_tenant_id uuid, p_ref_type text, p_ref_id text)
 RETURNS void
 LANGUAGE sql
AS $function$
  DELETE FROM public.gl_journals
   WHERE tenant_id = p_tenant_id
     AND reference_type = p_ref_type
     AND reference_id = p_ref_id;
$function$
