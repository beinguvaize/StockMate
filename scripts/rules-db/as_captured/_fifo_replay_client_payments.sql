CREATE OR REPLACE FUNCTION public._fifo_replay_client_payments(p_tenant_id uuid, p_client_id text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
-- credit_part_payment_is_a_payment (20270101)
DECLARE
  sale_rec     RECORD;
  v_pool       NUMERIC;
  v_alloc      NUMERIC;
  v_new_status TEXT;
  v_prev_flag  TEXT := COALESCE(current_setting('app.fifo_replay', true), '');
BEGIN
  IF p_client_id IS NULL OR p_tenant_id IS NULL THEN RETURN; END IF;

  -- A "shopId" that is not a client of this shop can hold no payments
  -- (client_payments.client_id references clients): nothing to allocate, and
  -- a paid amount on such a bill is left as it was written.
  IF NOT EXISTS (SELECT 1 FROM public.clients
                  WHERE id = p_client_id AND tenant_id = p_tenant_id) THEN
    PERFORM public._recalc_outstanding_for_client(p_tenant_id, p_client_id);
    RETURN;
  END IF;

  -- The sales trigger stands aside for the replay's own writes.
  PERFORM set_config('app.fifo_replay', 'on', true);

  -- Pool = sum of all active (non-deleted) payments for this client.
  SELECT COALESCE(SUM(amount), 0) INTO v_pool
  FROM public.client_payments
  WHERE tenant_id = p_tenant_id
    AND client_id = p_client_id
    AND deleted_at IS NULL;

  -- FIFO across the oldest credit sales first. Every live credit sale gets a
  -- target (what the old reset-then-refill left on it); only a bill whose
  -- paid amount or status differs from its target is written.
  FOR sale_rec IN
    SELECT id, "totalAmount", "paidAmount", "paymentStatus"
    FROM public.sales
    WHERE tenant_id = p_tenant_id
      AND "shopId"  = p_client_id
      AND "paymentMethod" = 'CREDIT'
      AND deleted_at IS NULL
      AND voided_at  IS NULL
    ORDER BY date ASC, created_at ASC, id ASC
  LOOP
    IF v_pool > 0 THEN
      v_alloc      := LEAST(v_pool, sale_rec."totalAmount");
      v_new_status := CASE WHEN v_alloc >= sale_rec."totalAmount" THEN 'PAID' ELSE 'PARTIAL' END;
      v_pool       := v_pool - v_alloc;
    ELSE
      v_alloc      := 0;
      v_new_status := 'UNPAID';
    END IF;

    IF sale_rec."paidAmount" IS DISTINCT FROM v_alloc
       OR sale_rec."paymentStatus" IS DISTINCT FROM v_new_status THEN
      UPDATE public.sales
      SET "paidAmount" = v_alloc, "paymentStatus" = v_new_status
      WHERE id = sale_rec.id AND tenant_id = p_tenant_id;
    END IF;

    UPDATE public.invoices
    SET paid_amount = v_alloc, payment_status = v_new_status
    WHERE id = 'INV-' || sale_rec.id AND tenant_id = p_tenant_id
      AND (paid_amount IS DISTINCT FROM v_alloc OR payment_status IS DISTINCT FROM v_new_status);
  END LOOP;

  -- The old reset also cleared the invoices of voided credit sales.
  UPDATE public.invoices i
  SET paid_amount = 0, payment_status = 'UNPAID'
  FROM public.sales s
  WHERE i.id         = 'INV-' || s.id
    AND i.tenant_id  = p_tenant_id
    AND s.tenant_id  = p_tenant_id
    AND s."shopId"   = p_client_id
    AND s."paymentMethod" = 'CREDIT'
    AND s.deleted_at IS NULL
    AND s.voided_at  IS NOT NULL
    AND (i.paid_amount IS DISTINCT FROM 0 OR i.payment_status IS DISTINCT FROM 'UNPAID');

  -- Recompute clients.outstanding_balance.
  PERFORM public._recalc_outstanding_for_client(p_tenant_id, p_client_id);

  PERFORM set_config('app.fifo_replay', v_prev_flag, true);
END;
$function$
