CREATE OR REPLACE FUNCTION public.gl_txn_date(p_value text, p_fallback date DEFAULT CURRENT_DATE)
 RETURNS date
 LANGUAGE plpgsql
 STABLE
AS $function$
BEGIN
  RETURN COALESCE(NULLIF(left(p_value, 10), '')::date, p_fallback);
EXCEPTION WHEN OTHERS THEN
  RETURN p_fallback;
END
$function$
