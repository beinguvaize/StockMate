CREATE OR REPLACE FUNCTION public.gl_post_sale_receipts()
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
    IF OLD.ref_type = 'SALE' THEN
      PERFORM public.gl_drop_source_journal(OLD.tenant_id, 'SALE_RECEIPT', OLD.id::text);
    END IF;
    RETURN OLD;
  END IF;
  IF NEW.ref_type = 'SALE' OR (TG_OP = 'UPDATE' AND OLD.ref_type = 'SALE') THEN
    PERFORM public.gl_post_sale_receipt_row(NEW);
  END IF;
  -- The sale now has a real receipt, so the one inferred for it (history,
  -- below) goes: the money must not be counted twice.
  IF NEW.ref_type = 'SALE' AND NEW.ref_id IS NOT NULL THEN
    PERFORM public.gl_drop_source_journal(NEW.tenant_id, 'SALE_RECEIPT', 'SALE:' || NEW.ref_id);
  END IF;
  RETURN NEW;
END
$function$
