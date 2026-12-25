-- ============================================================================
-- A return in a shop without GST takes the bill's discount into account
-- ============================================================================
--
-- Goods of 1,000 with a discount of 100, so 900 paid: a return of all of it was
-- booked at 1,000, the figure the web or phone sent (units x rate). A bill with
-- GST has had its own rule since 20270171, and the till sends the right figure.
--
-- Now sales_return_refund_total works it out for such a bill too: the units
-- returned, less their part by value of the bill's discount. Delivery and
-- service charges are not in it. It is the till's own rule, so a till return
-- keeps its figure.
--
-- As before: bills with GST, bills without a discount, returns without a bill,
-- and bills whose lines hold no prices.
--
-- Only the body changes: same signature, owner, grants, search_path, STABLE.
-- process_sales_return is not touched; it calls this function already.
-- Undo: supabase/tests/no_gst_return_discount_undo.sql
-- ============================================================================
DO $patch$
DECLARE
  v_fn text := 'public.sales_return_refund_total(text,uuid,text,numeric)';
BEGIN
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure(v_fn)) IS DISTINCT FROM 'af85ecfcc45c196fe2bfd77eb76af8c1' THEN
    RAISE EXCEPTION '20270294: sales_return_refund_total is not the body this was written against; nothing changed';
  END IF;
  EXECUTE $def$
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
$def$;
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure(v_fn)) IS DISTINCT FROM '5ac5a7ff71c1c0bc08745cdc5f1d6132' THEN
    RAISE EXCEPTION '20270294: sales_return_refund_total did not come out as expected; nothing changed';
  END IF;
END
$patch$;
