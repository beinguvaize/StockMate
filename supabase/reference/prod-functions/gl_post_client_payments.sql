CREATE OR REPLACE FUNCTION public.gl_post_client_payments()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- collections_are_receipts (20270132)
BEGIN
  -- A restore puts back exactly what was saved. This trigger would
  -- re-post, re-derive or rewrite it, so it stands aside while one runs.
  IF public.is_restoring() THEN
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
  END IF;
  -- The replay only writes allocated_to: no money changed.
  IF TG_OP = 'UPDATE' AND COALESCE(current_setting('app.fifo_replay', true), '') = 'on' THEN
    RETURN NEW;
  END IF;
  IF TG_OP = 'DELETE' THEN
    PERFORM public.gl_drop_source_journal(OLD.tenant_id, 'PAYMENT', OLD.id::text);
    RETURN OLD;
  END IF;
  PERFORM public.gl_post_client_payment_row(NEW);
  RETURN NEW;
END
$function$
