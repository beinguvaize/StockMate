CREATE OR REPLACE FUNCTION public.sale_gst_amount(p_sale_id text, p_tax_mode text, p_total numeric)
 RETURNS numeric
 LANGUAGE sql
 STABLE
AS $function$
  WITH raw AS (
    SELECT ROUND(COALESCE(SUM(
      CASE WHEN upper(COALESCE(p_tax_mode,'EXCLUSIVE')) = 'NONE' THEN 0
           WHEN COALESCE(si.tax_rate,0) > 0 THEN
        CASE WHEN upper(COALESCE(p_tax_mode,'EXCLUSIVE')) = 'INCLUSIVE'
             THEN si.line_total - si.line_total / (1 + (si.tax_rate / 100.0))
             ELSE si.line_total * (si.tax_rate / 100.0)
        END
      ELSE 0 END), 0), 2) AS g
    FROM public.sale_items si
    WHERE si.sale_id = p_sale_id AND si.deleted_at IS NULL
  )
  SELECT CASE WHEN raw.g < 0 OR raw.g > COALESCE(p_total, 0) THEN 0 ELSE raw.g END
    FROM raw;
$function$
