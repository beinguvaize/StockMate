CREATE OR REPLACE FUNCTION public.sales_return_refund_total(p_return_id text, p_tenant_id uuid, p_sale_id text, p_client_total numeric)
 RETURNS numeric
 LANGUAGE sql
 STABLE
 SET search_path TO 'public'
AS $function$
  WITH f AS (
    SELECT COALESCE(bool_or(COALESCE(sa.gst_after_discount, false)), false) AS on_,
           GREATEST(ROUND(COALESCE(max(sa.discount), 0), 2), 0) AS d
      FROM public.sales sa
     WHERE p_sale_id IS NOT NULL AND sa.id = p_sale_id AND sa.tenant_id = p_tenant_id
  ), g AS (
    -- no_gst_return_discount (20270294): the bill's goods, without delivery or service charges
    SELECT COALESCE(sum(b.line_total), 0) AS goods
      FROM public.sale_items b
     WHERE p_sale_id IS NOT NULL AND b.sale_id = p_sale_id AND b.tenant_id = p_tenant_id AND b.deleted_at IS NULL
  ), m AS (
    SELECT upper(COALESCE((SELECT bp.tax_mode FROM public.business_profile bp
                            WHERE bp.tenant_id = p_tenant_id LIMIT 1), 'EXCLUSIVE')) AS mode
  ), l AS (
    SELECT count(*) AS n,
           sum(COALESCE(si.line_total, 0)) AS gross,
           sum(COALESCE(si.line_total, 0) - COALESCE(si.discount_share, 0)) AS net,
           sum(CASE WHEN COALESCE(si.tax_rate, 0) > 0
                    THEN (COALESCE(si.line_total, 0) - COALESCE(si.discount_share, 0)) * (si.tax_rate / 100.0)
                    ELSE 0 END) AS gst_on_top
      FROM public.sales_return_items si
     WHERE si.return_id = p_return_id AND si.tenant_id = p_tenant_id AND si.deleted_at IS NULL
  )
  SELECT CASE
           -- a shop without GST: the units returned, less their part by value of the bill's discount
           WHEN NOT f.on_ AND m.mode = 'NONE' AND f.d > 0 AND g.goods > 0 AND l.n > 0
             THEN ROUND(l.gross - LEAST(f.d, g.goods) * l.gross / g.goods, 2)
           WHEN NOT f.on_ OR l.n = 0 THEN p_client_total
           WHEN m.mode IN ('INCLUSIVE', 'NONE') THEN ROUND(l.net, 2)
           ELSE ROUND(l.net, 2) + ROUND(l.gst_on_top, 2)
         END
    FROM f, g, m, l;
$function$
