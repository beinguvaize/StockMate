CREATE OR REPLACE FUNCTION public._trg_sales_returns_recalc_outstanding()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- return_credit_in_client_balance (20270102)
BEGIN
  -- A restore puts back exactly what was saved. This trigger would
  -- re-post, re-derive or rewrite it, so it stands aside while one runs.
  IF public.is_restoring() THEN
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
  END IF;

  IF TG_OP = 'INSERT'
     OR (TG_OP = 'UPDATE' AND (
              OLD.client_id    IS DISTINCT FROM NEW.client_id
           OR OLD.total_amount IS DISTINCT FROM NEW.total_amount
           OR OLD.sale_id      IS DISTINCT FROM NEW.sale_id
           OR (OLD.deleted_at IS NULL) <> (NEW.deleted_at IS NULL))) THEN
    PERFORM public._recalc_outstanding_for_client(NEW.tenant_id, NULLIF(NEW.client_id, ''));
  END IF;

  IF TG_OP = 'DELETE'
     OR (TG_OP = 'UPDATE' AND OLD.client_id IS DISTINCT FROM NEW.client_id) THEN
    PERFORM public._recalc_outstanding_for_client(OLD.tenant_id, NULLIF(OLD.client_id, ''));
  END IF;

  RETURN NULL;
END;
$function$
