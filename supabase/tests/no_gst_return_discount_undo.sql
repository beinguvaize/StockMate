-- Undo of 20270294: a no-GST bill's return is booked at the figure the client sends again.
DO $patch$
DECLARE
  v_fn text := 'public.sales_return_refund_total(text,uuid,text,numeric)';
BEGIN
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure(v_fn)) IS DISTINCT FROM '5ac5a7ff71c1c0bc08745cdc5f1d6132' THEN
    RAISE EXCEPTION 'undo of 20270294: sales_return_refund_total is not the body 20270294 leaves; nothing changed';
  END IF;
  EXECUTE $def$
CREATE OR REPLACE FUNCTION public.sales_return_refund_total(p_return_id text, p_tenant_id uuid, p_sale_id text, p_client_total numeric)
 RETURNS numeric
 LANGUAGE sql
 STABLE
 SET search_path TO 'public'
AS $function$
  WITH f AS (
    SELECT COALESCE(bool_or(COALESCE(sa.gst_after_discount, false)), false) AS on_
      FROM public.sales sa
     WHERE p_sale_id IS NOT NULL AND sa.id = p_sale_id AND sa.tenant_id = p_tenant_id
  ), m AS (
    SELECT upper(COALESCE((SELECT bp.tax_mode FROM public.business_profile bp
                            WHERE bp.tenant_id = p_tenant_id LIMIT 1), 'EXCLUSIVE')) AS mode
  ), l AS (
    SELECT count(*) AS n,
           sum(COALESCE(si.line_total, 0) - COALESCE(si.discount_share, 0)) AS net,
           sum(CASE WHEN COALESCE(si.tax_rate, 0) > 0
                    THEN (COALESCE(si.line_total, 0) - COALESCE(si.discount_share, 0)) * (si.tax_rate / 100.0)
                    ELSE 0 END) AS gst_on_top
      FROM public.sales_return_items si
     WHERE si.return_id = p_return_id AND si.tenant_id = p_tenant_id AND si.deleted_at IS NULL
  )
  SELECT CASE
           WHEN NOT f.on_ OR l.n = 0 THEN p_client_total
           WHEN m.mode IN ('INCLUSIVE', 'NONE') THEN ROUND(l.net, 2)
           ELSE ROUND(l.net, 2) + ROUND(l.gst_on_top, 2)
         END
    FROM f, m, l;
$function$
$def$;
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure(v_fn)) IS DISTINCT FROM 'af85ecfcc45c196fe2bfd77eb76af8c1' THEN
    RAISE EXCEPTION 'undo of 20270294: sales_return_refund_total did not come back as it was; nothing changed';
  END IF;
END
$patch$;
