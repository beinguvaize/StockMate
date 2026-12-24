CREATE OR REPLACE FUNCTION public.current_indian_fy(p_date date DEFAULT CURRENT_DATE)
 RETURNS text
 LANGUAGE plpgsql
 IMMUTABLE
AS $function$
DECLARE
  y int;
BEGIN
  y := EXTRACT(YEAR FROM p_date)::int;
  IF EXTRACT(MONTH FROM p_date)::int < 4 THEN
    RETURN (y - 1)::text || '-' || RIGHT((y)::text, 2);
  ELSE
    RETURN y::text || '-' || RIGHT((y + 1)::text, 2);
  END IF;
END;
$function$
