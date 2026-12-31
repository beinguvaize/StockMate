CREATE OR REPLACE FUNCTION public.gl_post_sales_returns()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
BEGIN
  -- A restore puts back exactly what was saved. This trigger would
  -- re-post, re-derive or rewrite it, so it stands aside while one runs.
  IF public.is_restoring() THEN
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
  END IF;

  IF TG_OP = 'DELETE' THEN
    PERFORM public.gl_drop_source_journal(OLD.tenant_id, 'SALE_RETURN', OLD.id::text);
    RETURN OLD;
  END IF;

  -- Drops the journal, then posts it again unless the total is 0 or (20270167)
  -- the bill is voided.
  PERFORM public.gl_post_sales_return_row(NEW);
  RETURN NEW;
END;
$function$
