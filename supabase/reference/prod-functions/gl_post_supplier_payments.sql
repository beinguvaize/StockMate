CREATE OR REPLACE FUNCTION public.gl_post_supplier_payments()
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
    PERFORM public.gl_drop_source_journal(OLD.tenant_id, 'SUPPLIER_PAYMENT', OLD.id::text);
    RETURN OLD;
  END IF;
  PERFORM public.gl_post_supplier_payment_row(NEW);
  RETURN NEW;
END
$function$
