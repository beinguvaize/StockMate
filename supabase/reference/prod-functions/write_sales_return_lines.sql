CREATE OR REPLACE FUNCTION public.write_sales_return_lines(p_return_id text, p_tenant_id uuid, p_sale_id text, p_items jsonb)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
BEGIN
  IF jsonb_typeof(p_items) IS DISTINCT FROM 'array' THEN RETURN; END IF;

  BEGIN
  DELETE FROM public.sales_return_items WHERE return_id = p_return_id;

  INSERT INTO public.sales_return_items
    (tenant_id, return_id, line_no, product_id, product_name, hsn_code,
     quantity, rate, tax_rate, cess_rate, cost_price)
  SELECT p_tenant_id, p_return_id, s.ord::int,
    prod.id,
    s.it->>'name',
    nullif(trim(coalesce(s.it->>'hsn', '')), ''),
    s.quantity, s.rate, s.tax_rate, s.cess_rate,
    COALESCE(
      (SELECT c.unit_cost FROM public.sale_batch_consumption c
        WHERE c.sale_id = p_sale_id AND c.product_id = prod.id AND c.deleted_at IS NULL
        ORDER BY c.created_at LIMIT 1),
      prod."costPrice",
      0)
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
  WHERE (s.it->>'name') IS NOT NULL
    AND s.quantity IS NOT NULL AND s.rate IS NOT NULL AND s.quantity > 0;

  EXCEPTION WHEN OTHERS THEN
    RAISE WARNING 'write_sales_return_lines failed for return % (tenant %): %',
      p_return_id, p_tenant_id, SQLERRM;
  END;
END;
$function$
