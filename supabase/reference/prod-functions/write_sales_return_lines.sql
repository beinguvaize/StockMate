CREATE OR REPLACE FUNCTION public.write_sales_return_lines(p_return_id text, p_tenant_id uuid, p_sale_id text, p_items jsonb)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- gst_discount_followups (20270171)
DECLARE
  v_on boolean := false;
BEGIN
  IF jsonb_typeof(p_items) IS DISTINCT FROM 'array' THEN RETURN; END IF;

  -- A bill made by the gst_after_order_discount rule (20270170): its return
  -- lines carry the GST rate the bill charged and their part of its order
  -- discount, so the return gives back what the customer paid for them.
  IF p_sale_id IS NOT NULL THEN
    SELECT COALESCE(sa.gst_after_discount, false) INTO v_on
      FROM public.sales sa
     WHERE sa.id = p_sale_id AND sa.tenant_id = p_tenant_id;
    v_on := COALESCE(v_on, false);
  END IF;

  BEGIN
  DELETE FROM public.sales_return_items WHERE return_id = p_return_id;

  INSERT INTO public.sales_return_items
    (tenant_id, return_id, line_no, product_id, product_name, hsn_code,
     quantity, rate, tax_rate, cess_rate, cost_price, discount_share)
  SELECT p_tenant_id, p_return_id, s.ord::int,
    prod.id,
    s.it->>'name',
    nullif(trim(coalesce(s.it->>'hsn', '')), ''),
    s.quantity, s.rate,
    CASE WHEN sl.product_id IS NOT NULL THEN sl.tax_rate ELSE s.tax_rate END,
    s.cess_rate,
    COALESCE(
      (SELECT c.unit_cost FROM public.sale_batch_consumption c
        WHERE c.sale_id = p_sale_id AND c.product_id = prod.id AND c.deleted_at IS NULL
        ORDER BY c.created_at LIMIT 1),
      prod."costPrice",
      0),
    -- The product's share of the bill's discount per unit sold, times the
    -- units returned; never more than the line is worth.
    CASE WHEN sl.product_id IS NOT NULL AND sl.qty > 0 AND sl.share > 0
         THEN LEAST(ROUND(s.quantity * sl.share / sl.qty, 2), s.quantity * s.rate) END
  FROM (
    SELECT e.ord, e.it,
      CASE WHEN (e.it->>'quantity') ~ '^[0-9]+(\.[0-9]+)?$'
           THEN (e.it->>'quantity')::numeric END AS quantity,
      CASE WHEN (e.it->>'rate') ~ '^[0-9]+(\.[0-9]+)?$'
           THEN (e.it->>'rate')::numeric END AS rate,
      CASE WHEN coalesce(e.it->>'taxRate', '0') ~ '^[0-9]+(\.[0-9]+)?$'
           THEN coalesce(e.it->>'taxRate', '0')::numeric ELSE 0 END AS tax_rate,
      CASE WHEN coalesce(e.it->>'cess', '0') ~ '^[0-9]+(\.[0-9]+)?$'
           THEN coalesce(e.it->>'cess', '0')::numeric ELSE 0 END AS cess_rate
    FROM jsonb_array_elements(p_items) WITH ORDINALITY AS e(it, ord)
  ) s
  LEFT JOIN public.products prod
    ON prod.id = (s.it->>'id') AND prod.tenant_id = p_tenant_id
  LEFT JOIN (
    SELECT si.product_id,
           sum(COALESCE(si.quantity, 0)) AS qty,
           sum(COALESCE(sh.share, 0)) AS share,
           (array_agg(si.tax_rate ORDER BY si.line_no))[1] AS tax_rate
      FROM public.sale_items si
      LEFT JOIN public.sale_order_discount_shares(p_sale_id) sh ON sh.line_no = si.line_no
     WHERE v_on AND si.sale_id = p_sale_id AND si.tenant_id = p_tenant_id
       AND si.deleted_at IS NULL AND si.product_id IS NOT NULL
     GROUP BY si.product_id
  ) sl ON sl.product_id = (s.it->>'id')
  WHERE (s.it->>'name') IS NOT NULL
    AND s.quantity IS NOT NULL AND s.rate IS NOT NULL AND s.quantity > 0;

  EXCEPTION WHEN OTHERS THEN
    RAISE WARNING 'write_sales_return_lines failed for return % (tenant %): %',
      p_return_id, p_tenant_id, SQLERRM;
  END;
END;
$function$
