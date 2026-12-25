-- Undo of 20270295: returns go by the shop's setting of the day again. The ways kept on the
-- bills go with the column. Takes nothing else back. Refuses while a function that is not
-- of 20270295 uses that column or its two functions: undo that one first (20270296's
-- till_process_sale would refuse every till bill without the column).
-- Known limit: it looks for the names in small letters, in functions of schema public whose
-- name is not one of its own five. A function that writes the column in capitals, one in another
-- schema, or an overload of one of those five is not noticed. None exists (25 Dec 2026).
DO $patch$
DECLARE
  v_used text;
BEGIN
  PERFORM set_config('lock_timeout', '5s', true);
  SELECT string_agg(p.proname, ', ' ORDER BY p.proname) INTO v_used
    FROM pg_proc p
   WHERE p.pronamespace = 'public'::regnamespace
     AND p.prosrc ~ '\m(gst_mode|sale_gst_way|sales_return_figures)\M'
     AND p.proname NOT IN ('tg_sales_gst_mode', 'sale_gst_way', 'sales_return_figures', 'sales_return_refund_total', '_client_refund_insert');
  IF v_used IS NOT NULL THEN
    RAISE EXCEPTION 'undo of 20270295: still used by %; undo that first; nothing changed', v_used;
  END IF;
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure('public.sales_return_refund_total(text,uuid,text,numeric)')) IS DISTINCT FROM '80124c04157ce90240843ada6c367234' THEN
    RAISE EXCEPTION 'undo of 20270295: sales_return_refund_total is not the body 20270295 leaves; nothing changed';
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
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure('public.sales_return_refund_total(text,uuid,text,numeric)')) IS DISTINCT FROM '5ac5a7ff71c1c0bc08745cdc5f1d6132' THEN
    RAISE EXCEPTION 'undo of 20270295: sales_return_refund_total did not come back as it was; nothing changed';
  END IF;
  DROP TRIGGER trg_sales_gst_mode_new ON public.sales;
  DROP TRIGGER trg_sales_gst_mode_edit ON public.sales;
  DROP FUNCTION public.tg_sales_gst_mode();
  EXECUTE replace(replace(pg_get_functiondef('public._client_refund_insert(text,uuid,text,text,numeric,text,date,text,text,text)'::regprocedure),
$a$    -- bill_keeps_gst_way (20270295): the screen sends its own figure of the return. The last
    -- return of a bill settles a rounding on top: then what is booked is what is paid.
    IF p_source = 'RETURN' AND v_amount <> v_value AND abs(v_amount - v_value) <= 1 THEN
      SELECT ROUND(f.own, 2) INTO v_own
        FROM public.sales_returns r,
             public.sales_return_figures(r.id, p_tenant_id, r.sale_id,
               (SELECT ROUND(sum(i.line_total), 2) FROM public.sales_return_items i
                 WHERE i.return_id = r.id AND i.tenant_id = p_tenant_id AND i.deleted_at IS NULL)) f
       WHERE r.id = p_return_id AND r.tenant_id = p_tenant_id;
      IF (v_amount > v_value AND v_amount <= v_own) OR (v_client IS NULL AND v_amount = v_own) THEN
        v_amount := v_value;
      END IF;
    END IF;
$a$, ''),
    E'  v_own     numeric;\n', '');
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure('public._client_refund_insert(text,uuid,text,text,numeric,text,date,text,text,text)')) IS DISTINCT FROM 'd995aed557425cddb6f0b1d50a6e1396' THEN
    RAISE EXCEPTION 'undo of 20270295: _client_refund_insert did not come back as it was; nothing changed';
  END IF;
  DROP FUNCTION public.sales_return_figures(text, uuid, text, numeric);
  DROP FUNCTION public.sale_gst_way(text, uuid);
  ALTER TABLE public.sales DROP COLUMN gst_mode;
END
$patch$;
