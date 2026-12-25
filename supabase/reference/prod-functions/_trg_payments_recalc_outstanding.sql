CREATE OR REPLACE FUNCTION public._trg_payments_recalc_outstanding()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- collections_are_receipts (20270132)
DECLARE
  v_client_id text;
  v_tenant_id uuid;
BEGIN
  -- A restore puts back exactly what was saved. This trigger would
  -- re-post, re-derive or rewrite it, so it stands aside while one runs.
  IF public.is_restoring() THEN
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
  END IF;

  -- The replay writing a receipt's allocated_to: it is already running.
  IF COALESCE(current_setting('app.fifo_replay', true), '') = 'on' THEN
    RETURN NULL;
  END IF;

  IF TG_OP = 'DELETE' THEN
    v_client_id := OLD.client_id;
    v_tenant_id := OLD.tenant_id;
  ELSIF TG_OP = 'INSERT' THEN
    v_client_id := NEW.client_id;
    v_tenant_id := NEW.tenant_id;
  ELSE -- UPDATE
    v_client_id := NEW.client_id;
    v_tenant_id := NEW.tenant_id;
    -- Client changed → replay old side too.
    IF OLD.client_id IS DISTINCT FROM NEW.client_id THEN
      PERFORM public._fifo_replay_client_payments(OLD.tenant_id, OLD.client_id);
    END IF;
  END IF;

  -- Always do full FIFO replay: sales.paidAmount + invoices.paid_amount +
  -- clients.outstanding_balance all stay in sync on every payment change.
  PERFORM public._fifo_replay_client_payments(v_tenant_id, v_client_id);
  RETURN NULL;
END;
$function$
