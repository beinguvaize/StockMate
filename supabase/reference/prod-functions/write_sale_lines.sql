CREATE OR REPLACE FUNCTION public.write_sale_lines(p_sale_id text, p_tenant_id uuid, p_items jsonb)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
BEGIN
  IF jsonb_typeof(p_items) IS DISTINCT FROM 'array' THEN RETURN; END IF;

  BEGIN
  DELETE FROM public.sale_items WHERE sale_id = p_sale_id;

  INSERT INTO public.sale_items
    (tenant_id, sale_id, line_no, product_id, product_name, hsn_code,
     quantity, rate, tax_rate, cess_rate,
     discount, unit, sell_unit_name, sell_qty, sell_unit_price)
  SELECT
    p_tenant_id, p_sale_id, s.ord::int,
    (SELECT p.id FROM public.products p
      WHERE p.id = (s.it->>'id') AND p.tenant_id = p_tenant_id),
    s.it->>'name',
    nullif(trim(coalesce(s.it->>'hsn', '')), ''),
    s.quantity, s.rate, s.tax_rate, s.cess_rate,
    s.discount,
    nullif(trim(coalesce(s.it->>'uqc', s.it->>'unit', '')), ''),
    nullif(trim(coalesce(s.it->>'sellUnitName', '')), ''),
    s.sell_qty, s.sell_unit_price
  FROM (
    SELECT e.ord, e.it,
      CASE WHEN (e.it->>'quantity') ~ '^[0-9]+(\.[0-9]+)?$'
           THEN (e.it->>'quantity')::numeric END AS quantity,
      CASE WHEN (e.it->>'rate') ~ '^[0-9]+(\.[0-9]+)?$'
           THEN (e.it->>'rate')::numeric END AS rate,
      CASE WHEN coalesce(e.it->>'taxRate', '0') ~ '^[0-9]+(\.[0-9]+)?$'
           THEN coalesce(e.it->>'taxRate', '0')::numeric ELSE 0 END AS tax_rate,
      CASE WHEN coalesce(e.it->>'cess', '0') ~ '^[0-9]+(\.[0-9]+)?$'
           THEN coalesce(e.it->>'cess', '0')::numeric ELSE 0 END AS cess_rate,
      CASE WHEN coalesce(e.it->>'discount', '0') ~ '^[0-9]+(\.[0-9]+)?$'
           THEN coalesce(e.it->>'discount', '0')::numeric ELSE 0 END AS discount,
      CASE WHEN (e.it->>'sellQty') ~ '^[0-9]*\.?[0-9]+$'
            AND (e.it->>'sellQty')::numeric > 0
           THEN (e.it->>'sellQty')::numeric END AS sell_qty,
      CASE WHEN (e.it->>'sellUnitPrice') ~ '^[0-9]*\.?[0-9]+$'
           THEN (e.it->>'sellUnitPrice')::numeric END AS sell_unit_price
    FROM jsonb_array_elements(p_items) WITH ORDINALITY AS e(it, ord)
  ) s
  WHERE (s.it->>'name') IS NOT NULL
    AND s.quantity IS NOT NULL
    AND s.rate     IS NOT NULL
    AND s.quantity > 0;

  INSERT INTO public.sale_item_serials (tenant_id, sale_item_id, serial)
  SELECT p_tenant_id, si.id, trim(ser.value)
    FROM jsonb_array_elements(p_items) WITH ORDINALITY AS e(it, ord)
    JOIN public.sale_items si
      ON si.sale_id = p_sale_id AND si.line_no = e.ord::int
   CROSS JOIN LATERAL jsonb_array_elements_text(
         CASE WHEN jsonb_typeof(e.it->'imeis') = 'array'
              THEN e.it->'imeis' ELSE '[]'::jsonb END) AS ser(value)
   WHERE length(trim(ser.value)) > 0
  ON CONFLICT (sale_item_id, serial) DO NOTHING;

  EXCEPTION WHEN OTHERS THEN
    RAISE WARNING 'write_sale_lines failed for sale % (tenant %): %',
      p_sale_id, p_tenant_id, SQLERRM;
  END;
END;
$function$
