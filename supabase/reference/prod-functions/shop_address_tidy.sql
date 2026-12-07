CREATE OR REPLACE FUNCTION public.shop_address_tidy(p text)
 RETURNS text
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO 'public'
AS $function$
  SELECT regexp_replace(btrim(regexp_replace(COALESCE(p, ''), '\s+', ' ', 'g')), '^[,\s]+|[,\s]+$', '', 'g')
$function$
