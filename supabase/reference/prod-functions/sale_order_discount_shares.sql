CREATE OR REPLACE FUNCTION public.sale_order_discount_shares(p_sale_id text)
 RETURNS TABLE(line_no integer, share numeric)
 LANGUAGE sql
 STABLE
 SET search_path TO 'public'
AS $function$
  WITH s AS (
    SELECT COALESCE(sa.gst_after_discount, false) AS on_,
           GREATEST(ROUND(COALESCE(sa.discount, 0), 2), 0) AS d
      FROM public.sales sa
     WHERE sa.id = p_sale_id
     LIMIT 1
  ), l AS (
    SELECT si.line_no, COALESCE(si.line_total, 0) AS lt
      FROM public.sale_items si
     WHERE si.sale_id = p_sale_id AND si.deleted_at IS NULL
  ), t AS (
    SELECT COALESCE(sum(lt), 0) AS tot, max(line_no) AS last FROM l
  ), sh AS (
    -- Never more than the lines are worth.
    SELECT l.line_no, l.lt, t.last,
           CASE WHEN s.on_ AND s.d > 0 AND t.tot > 0 THEN LEAST(s.d, t.tot) ELSE 0 END AS d,
           t.tot
      FROM l CROSS JOIN t LEFT JOIN s ON true
  ), r AS (
    SELECT sh.line_no, sh.last, sh.d,
           CASE WHEN sh.d = 0 THEN 0 ELSE ROUND(sh.d * sh.lt / sh.tot, 2) END AS part
      FROM sh
  )
  SELECT r.line_no,
         CASE WHEN r.d = 0 THEN 0
              WHEN r.line_no = r.last
                THEN r.d - COALESCE((SELECT sum(o.part) FROM r o WHERE o.line_no <> r.last), 0)
              ELSE r.part END
    FROM r;
$function$
