CREATE OR REPLACE FUNCTION public._trg_sales_recalc_outstanding()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- collections_are_receipts (20270132)
-- credit_part_payment_is_a_payment (20270101)
DECLARE
  v_replay  boolean := false;
  v_changed boolean := false;
  v_spread  boolean := false;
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

  -- receipt_money_respreads (20270233): edit_sale replays this bill's client
  -- itself, once, after its own writes (same client only).
  IF TG_OP = 'UPDATE' AND NEW.id = COALESCE(current_setting('app.sale_edit_replay', true), '')
     AND OLD."shopId" IS NOT DISTINCT FROM NEW."shopId" THEN
    RETURN NULL;
  END IF;

  IF TG_OP = 'INSERT' THEN
    v_spread := NEW."shopId" IS NOT NULL AND EXISTS (
      SELECT 1 FROM public.client_payments cp
       WHERE cp.tenant_id = NEW.tenant_id AND cp.client_id = NEW."shopId"
         AND cp.allocated_to IS NOT NULL AND cp.deleted_at IS NULL);
    IF NEW."shopId" IS NOT NULL AND (NEW."paymentMethod" = 'CREDIT' OR v_spread) THEN
      PERFORM public._fifo_replay_client_payments(NEW.tenant_id, NEW."shopId");
    ELSE
      PERFORM public._recalc_outstanding_for_client(NEW.tenant_id, NEW."shopId");
    END IF;
  ELSIF TG_OP = 'DELETE' THEN
    IF OLD."shopId" IS NOT NULL
       AND (OLD."paymentMethod" = 'CREDIT' OR COALESCE(OLD.receipt_paid, 0) <> 0) THEN
      PERFORM public._fifo_replay_client_payments(OLD.tenant_id, OLD."shopId");
    ELSE
      PERFORM public._recalc_outstanding_for_client(OLD.tenant_id, OLD."shopId");
    END IF;
  ELSE
    v_changed := OLD."totalAmount"   IS DISTINCT FROM NEW."totalAmount"
              OR OLD."shopId"        IS DISTINCT FROM NEW."shopId"
              OR OLD."paymentMethod" IS DISTINCT FROM NEW."paymentMethod"
              OR OLD.date            IS DISTINCT FROM NEW.date
              OR OLD.created_at      IS DISTINCT FROM NEW.created_at
              OR (OLD.deleted_at IS NULL) <> (NEW.deleted_at IS NULL)
              OR (OLD.voided_at  IS NULL) <> (NEW.voided_at  IS NULL);
    v_replay := (OLD."paymentMethod" = 'CREDIT' OR NEW."paymentMethod" = 'CREDIT') AND v_changed;

    -- A non-credit bill: when receipt money is or may be on it, a change to
    -- the bill or to its own paid amount re-spreads the client's receipts.
    IF NOT v_replay
       AND (v_changed
            OR OLD."paidAmount"    IS DISTINCT FROM NEW."paidAmount"
            OR OLD."paymentStatus" IS DISTINCT FROM NEW."paymentStatus") THEN
      v_replay := COALESCE(OLD.receipt_paid, 0) <> 0 OR COALESCE(NEW.receipt_paid, 0) <> 0
        OR EXISTS (SELECT 1 FROM public.client_payments cp
                    WHERE cp.tenant_id = NEW.tenant_id
                      AND cp.client_id IN (NEW."shopId", OLD."shopId")
                      AND cp.allocated_to IS NOT NULL AND cp.deleted_at IS NULL);
    END IF;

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
