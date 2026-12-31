CREATE OR REPLACE FUNCTION public.sales_return_gst_amount(p_return_id text, p_tenant_id uuid, p_tax_mode text, p_total numeric)
 RETURNS numeric
 LANGUAGE sql
 STABLE
AS $function$
  -- gst_discount_followups (20270171): discount_share is the line's part of
  -- the original bill's order discount (NULL = none), so a return of a
  -- discounted bill reverses the GST that bill actually charged.
  WITH raw AS (
    SELECT ROUND(COALESCE(SUM(
      CASE WHEN upper(COALESCE(p_tax_mode,'EXCLUSIVE')) = 'NONE' THEN 0
           -- The rate BILLED on this line, recorded at the time of return.
           -- Not products."taxRate", which is whatever the slab happens to be
           -- today and may have changed since the invoice was raised.
           WHEN COALESCE(si.tax_rate,0) > 0 THEN
        CASE WHEN upper(COALESCE(p_tax_mode,'EXCLUSIVE')) = 'INCLUSIVE'
             THEN (si.line_total - COALESCE(si.discount_share, 0))
                  - (si.line_total - COALESCE(si.discount_share, 0)) / (1 + (si.tax_rate / 100.0))
             ELSE (si.line_total - COALESCE(si.discount_share, 0)) * (si.tax_rate / 100.0)
        END
      ELSE 0 END), 0), 2) AS g
    FROM public.sales_return_items si
    WHERE si.return_id = p_return_id AND si.deleted_at IS NULL
  )
  SELECT CASE WHEN raw.g < 0 OR raw.g > COALESCE(p_total, 0) THEN 0 ELSE raw.g END
    FROM raw;
$function$
