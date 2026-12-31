CREATE OR REPLACE FUNCTION public.resolve_adjustment_cost(p_tenant_id uuid, p_product_id text, p_on_date date)
 RETURNS TABLE(unit_cost numeric, basis text)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
BEGIN
  -- 1. What the product last actually cost, per a supplier bill on or before
  --    the adjustment date.
  RETURN QUERY
    SELECT b.unit_cost, 'LAST_KNOWN'::text
    FROM public.product_batches b
    WHERE b.tenant_id = p_tenant_id
      AND b.product_id = p_product_id
      AND b.purchase_id IS NOT NULL
      AND b.deleted_at IS NULL
      AND b.received_date <= p_on_date
      AND b.unit_cost > 0
    ORDER BY b.received_date DESC, b.created_at DESC
    LIMIT 1;
  IF FOUND THEN RETURN; END IF;

  -- 2. Never purchased: the product's own cost price. Still a guess, and
  --    labelled ESTIMATED so it keeps showing on the unverified-cost screen.
  RETURN QUERY
    SELECT p."costPrice"::numeric, 'ESTIMATED'::text
    FROM public.products p
    WHERE p.id = p_product_id
      AND p.tenant_id = p_tenant_id
      AND COALESCE(p."costPrice", 0) > 0;
END;
$function$
