CREATE OR REPLACE FUNCTION public._trg_sales_recalc_outstanding()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- credit_part_payment_is_a_payment (20270101)
DECLARE
  v_replay boolean := false;
BEGIN
  -- A restore puts back exactly what was saved. This trigger would
  -- re-post, re-derive or rewrite it, so it stands aside while one runs.
  IF public.is_restoring() THEN
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
  END IF;

  -- The replay's own writes: it re-sums the balance itself when it is done.
  IF COALESCE(current_setting('app.fifo_replay', true), '') = 'on' THEN
    RETURN NULL;
  END IF;

  IF TG_OP = 'INSERT' THEN
    IF NEW."paymentMethod" = 'CREDIT' AND NEW."shopId" IS NOT NULL THEN
      PERFORM public._fifo_replay_client_payments(NEW.tenant_id, NEW."shopId");
    ELSE
      PERFORM public._recalc_outstanding_for_client(NEW.tenant_id, NEW."shopId");
    END IF;
  ELSIF TG_OP = 'DELETE' THEN
    IF OLD."paymentMethod" = 'CREDIT' AND OLD."shopId" IS NOT NULL THEN
      PERFORM public._fifo_replay_client_payments(OLD.tenant_id, OLD."shopId");
    ELSE
      PERFORM public._recalc_outstanding_for_client(OLD.tenant_id, OLD."shopId");
    END IF;
  ELSE
    v_replay := (OLD."paymentMethod" = 'CREDIT' OR NEW."paymentMethod" = 'CREDIT')
      AND (   OLD."totalAmount"   IS DISTINCT FROM NEW."totalAmount"
           OR OLD."shopId"        IS DISTINCT FROM NEW."shopId"
           OR OLD."paymentMethod" IS DISTINCT FROM NEW."paymentMethod"
           OR OLD.date            IS DISTINCT FROM NEW.date
           OR OLD.created_at      IS DISTINCT FROM NEW.created_at
           OR (OLD.deleted_at IS NULL) <> (NEW.deleted_at IS NULL)
           OR (OLD.voided_at  IS NULL) <> (NEW.voided_at  IS NULL));
    IF v_replay THEN
      PERFORM public._fifo_replay_client_payments(NEW.tenant_id, NEW."shopId");
      IF OLD."shopId" IS DISTINCT FROM NEW."shopId" THEN
        PERFORM public._fifo_replay_client_payments(OLD.tenant_id, OLD."shopId");
      END IF;
    ELSE
      PERFORM public._recalc_outstanding_for_client(NEW.tenant_id, NEW."shopId");
      IF OLD."shopId" IS DISTINCT FROM NEW."shopId" THEN
        PERFORM public._recalc_outstanding_for_client(OLD.tenant_id, OLD."shopId");
      END IF;
    END IF;
  END IF;
  RETURN NULL;
END;
$function$
