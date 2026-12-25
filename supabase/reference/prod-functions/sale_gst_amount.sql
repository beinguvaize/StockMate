CREATE OR REPLACE FUNCTION public.sale_gst_amount(p_sale_id text, p_tax_mode text, p_total numeric)
 RETURNS numeric
 LANGUAGE sql
 STABLE
AS $function$
  -- gst_discount_followups (20270171)
  WITH f AS (
    -- Only a bill made by the gst_after_order_discount rule, with a discount,
    -- has shares; every other bill skips the shares call entirely.
    SELECT COALESCE(bool_or(COALESCE(sa.gst_after_discount, false) AND COALESCE(sa.discount, 0) > 0), false) AS on_
      FROM public.sales sa
     WHERE sa.id = p_sale_id
  ), sh AS MATERIALIZED (
    SELECT x.line_no, x.share
      FROM public.sale_order_discount_shares(p_sale_id) x
     WHERE (SELECT f.on_ FROM f)
  ), raw AS (
    SELECT ROUND(COALESCE(SUM(
      CASE WHEN upper(COALESCE(p_tax_mode,'EXCLUSIVE')) = 'NONE' THEN 0
           WHEN COALESCE(si.tax_rate,0) > 0 THEN
        -- The line's share of the order discount comes off first (0 on every
        -- bill not made by that rule): EXCLUSIVE adds GST on what is left,
        -- INCLUSIVE takes GST out of what is left.
        CASE WHEN upper(COALESCE(p_tax_mode,'EXCLUSIVE')) = 'INCLUSIVE'
             THEN (si.line_total - COALESCE(sh.share, 0))
                  - (si.line_total - COALESCE(sh.share, 0)) / (1 + (si.tax_rate / 100.0))
             ELSE (si.line_total - COALESCE(sh.share, 0)) * (si.tax_rate / 100.0)
        END
      ELSE 0 END), 0), 2) AS g
    FROM public.sale_items si
    LEFT JOIN sh ON sh.line_no = si.line_no
    WHERE si.sale_id = p_sale_id AND si.deleted_at IS NULL
  )
  -- The clamp the ledger always had and the P&L never did. GST larger than the
  -- bill, or negative, means the line data is wrong; posting zero is the
  -- ledger's long-standing choice and is now BOTH surfaces' choice.
  SELECT CASE WHEN raw.g < 0 OR raw.g > COALESCE(p_total, 0) THEN 0 ELSE raw.g END
    FROM raw;
$function$
