CREATE OR REPLACE FUNCTION public.gl_is_credit_purchase(p_type text)
 RETURNS boolean
 LANGUAGE sql
 IMMUTABLE
AS $function$
  SELECT upper(COALESCE(p_type, 'CREDIT')) IN ('CREDIT', 'UDHAAR', 'POST-CAPITAL')
$function$
