CREATE OR REPLACE FUNCTION public.get_pl_ranged(p_tenant_id uuid, p_from date, p_to date)
 RETURNS TABLE(revenue_net numeric, output_gst numeric, cogs numeric, returns_total numeric, expenses numeric, gross_profit numeric, net_profit numeric)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE v_tax_mode text;
BEGIN
  IF NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Access denied';
  END IF;
  SELECT COALESCE(tax_mode,'EXCLUSIVE') INTO v_tax_mode
    FROM public.business_profile WHERE tenant_id = p_tenant_id;

  RETURN QUERY
  WITH sale_gst AS (
    -- The GST rule is NOT restated here any more; it is called. The join to
    -- sale_items and the GROUP BY went with it.
    SELECT sr.id, sr.gross, sr.ic,
           public.sale_gst_amount(sr.id, v_tax_mode, sr.gross) AS ig
    FROM (
      SELECT s.id, s."totalAmount" AS gross, COALESCE(s."totalCogs",0) AS ic
      FROM public.sales s
      WHERE s.tenant_id = p_tenant_id AND s.deleted_at IS NULL
        AND s.voided_at IS NULL
        -- Identical to gl_post_sales's exclusion set. Keep them the same.
        AND upper(COALESCE(s.status,''))          NOT IN ('VOIDED','VOID','CANCELLED','FAILED','REFUNDED')
        AND upper(COALESCE(s."paymentStatus",'')) NOT IN ('VOIDED','VOID','CANCELLED','FAILED','REFUNDED')
        AND s.date::date BETWEEN p_from AND p_to
    ) sr
  ),
  agg AS (
    SELECT COALESCE(SUM(gross),0) AS rev_gross,
           COALESCE(SUM(ig),0)    AS tgst,
           -- In full. Was ic * (gross - ig) / gross.
           COALESCE(SUM(ic),0)    AS tcogs
    FROM sale_gst
  ),
  ret AS (
    SELECT COALESCE(SUM(rg.gross),0) AS tret_gross,
           COALESCE(SUM(rg.rgst),0)  AS tret_gst,
           -- In full. Was rcogs * (gross - rgst) / gross.
           COALESCE(SUM(rg.rcogs),0) AS tret_cogs
    FROM (
      SELECT r.id, r.total_amount AS gross,
        public.sales_return_gst_amount(r.id, p_tenant_id, v_tax_mode, r.total_amount) AS rgst,
        (SELECT COALESCE(SUM(si.quantity * COALESCE(si.cost_price,0)), 0)
           FROM public.sales_return_items si
          WHERE si.return_id = r.id AND si.deleted_at IS NULL) AS rcogs
      FROM public.sales_returns r
      -- The ledger drops a deleted return's journal; the P&L must drop the
      -- return. Same rows excluded on both surfaces.
      WHERE r.tenant_id = p_tenant_id AND r.deleted_at IS NULL
        AND r.date::date BETWEEN p_from AND p_to
        -- 20270167: a voided bill's return goes with the bill, as in the GL.
        AND NOT (r.sale_id IS NOT NULL AND public.sale_void_for_books(p_tenant_id, r.sale_id))
    ) rg
  ),
  exp AS (
    SELECT COALESCE(SUM(amount),0) AS texp
    FROM public.expenses
    WHERE tenant_id = p_tenant_id AND deleted_at IS NULL
      AND COALESCE(exclude_from_pl, false) = false
      AND date::date BETWEEN p_from AND p_to
  )
  SELECT
    ROUND(a.rev_gross - a.tgst - (r.tret_gross - r.tret_gst), 2),
    ROUND(a.tgst - r.tret_gst, 2),
    ROUND(a.tcogs - r.tret_cogs, 2),
    ROUND(r.tret_gross, 2),
    ROUND(e.texp, 2),
    ROUND((a.rev_gross - a.tgst - (r.tret_gross - r.tret_gst)) - (a.tcogs - r.tret_cogs), 2),
    ROUND((a.rev_gross - a.tgst - (r.tret_gross - r.tret_gst)) - (a.tcogs - r.tret_cogs) - e.texp, 2)
  FROM agg a, ret r, exp e;
END;
$function$
