CREATE OR REPLACE FUNCTION public._fifo_replay_client_payments(p_tenant_id uuid, p_client_id text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- collections_are_receipts (20270132)
-- credit_part_payment_is_a_payment (20270101)
DECLARE
  v_prev_flag  text := COALESCE(current_setting('app.fifo_replay', true), '');
  v_ids        text[];
  v_total      numeric[];
  v_credit     boolean[];
  v_base       numeric[];   -- old money on the bill (credit: old receipts; other: its own)
  v_new        numeric[];   -- new receipts' money on the bill
  v_paid       numeric[];
  v_status     text[];
  v_rpaid      numeric[];
  v_n          int;
  i            int;
  v_pool       numeric;
  v_take       numeric;
  v_left       numeric;
  v_alloc      jsonb;
  v_target     numeric;
  v_tstatus    text;
  pay          record;
  v_bill       text;
BEGIN
  IF p_client_id IS NULL OR p_tenant_id IS NULL THEN RETURN; END IF;

  -- receipt_money_respreads (20270233): one replay per client at a time.
  -- edit_sale takes the same lock before its bill row lock; re-entrant in
  -- one transaction.
  PERFORM pg_advisory_xact_lock(hashtextextended('client:' || p_tenant_id::text || ':' || p_client_id, 0));

  -- A "shopId" that is not a client of this shop can hold no payments
  -- (client_payments.client_id references clients): nothing to allocate, and
  -- a paid amount on such a bill is left as it was written.
  IF NOT EXISTS (SELECT 1 FROM public.clients
                  WHERE id = p_client_id AND tenant_id = p_tenant_id) THEN
    PERFORM public._recalc_outstanding_for_client(p_tenant_id, p_client_id);
    RETURN;
  END IF;

  -- The sales and payments triggers stand aside for the replay's own writes.
  PERFORM set_config('app.fifo_replay', 'on', true);

  -- The client's live bills, oldest first.
  SELECT array_agg(s.id ORDER BY s.date ASC, s.created_at ASC, s.id ASC),
         array_agg(ROUND(COALESCE(s."totalAmount", 0)::numeric, 2) ORDER BY s.date ASC, s.created_at ASC, s.id ASC),
         array_agg((s."paymentMethod" = 'CREDIT') ORDER BY s.date ASC, s.created_at ASC, s.id ASC),
         array_agg(CASE
             WHEN s."paymentMethod" = 'CREDIT' THEN 0
             -- A non-credit bill with no receipt money that is not open (PAID,
             -- COMPLETED, a legacy cash sale with no paidAmount...) is settled:
             -- receipts never land on it.
             WHEN COALESCE(s.receipt_paid, 0) = 0
                  AND UPPER(COALESCE(s."paymentStatus", '')) NOT IN ('UNPAID','PARTIAL','PENDING','CREDIT')
               THEN ROUND(COALESCE(s."totalAmount", 0)::numeric, 2)
             ELSE LEAST(ROUND(COALESCE(s."totalAmount", 0)::numeric, 2),
                        GREATEST(0, ROUND((COALESCE(s."paidAmount", 0) - COALESCE(s.receipt_paid, 0))::numeric, 2)))
           END ORDER BY s.date ASC, s.created_at ASC, s.id ASC),
         array_agg(COALESCE(s."paidAmount", 0) ORDER BY s.date ASC, s.created_at ASC, s.id ASC),
         array_agg(s."paymentStatus" ORDER BY s.date ASC, s.created_at ASC, s.id ASC),
         array_agg(COALESCE(s.receipt_paid, 0) ORDER BY s.date ASC, s.created_at ASC, s.id ASC)
    INTO v_ids, v_total, v_credit, v_base, v_paid, v_status, v_rpaid
    FROM public.sales s
   WHERE s.tenant_id = p_tenant_id
     AND s."shopId"  = p_client_id
     AND s.deleted_at IS NULL
     AND s.voided_at  IS NULL;

  v_n := COALESCE(array_length(v_ids, 1), 0);
  v_new := array_fill(0::numeric, ARRAY[GREATEST(v_n, 1)]);

  -- 1. Old receipts over credit bills, oldest first (the allocation as it was).
  SELECT COALESCE(SUM(amount), 0) INTO v_pool
    FROM public.client_payments
   WHERE tenant_id = p_tenant_id AND client_id = p_client_id
     AND deleted_at IS NULL AND allocated_to IS NULL;

  FOR i IN 1..v_n LOOP
    IF v_credit[i] THEN
      v_take := LEAST(v_pool, v_total[i]);
      IF v_take < 0 THEN v_take := 0; END IF;
      v_base[i] := v_take;
      v_pool := v_pool - v_take;
    END IF;
  END LOOP;

  -- 2. New receipts, oldest first: the bill each names, then oldest bill first.
  FOR pay IN
    SELECT id, amount, for_sale_id, for_bills, allocated_to
      FROM public.client_payments
     WHERE tenant_id = p_tenant_id AND client_id = p_client_id
       AND deleted_at IS NULL AND allocated_to IS NOT NULL
     ORDER BY date ASC, created_at ASC, id ASC
  LOOP
    v_left  := GREATEST(0, ROUND(COALESCE(pay.amount, 0)::numeric, 2));
    v_alloc := '[]'::jsonb;

    -- The bills the receipt names, in order: the one bill of a Record
    -- payment (for_sale_id), or the bills ticked on Collect payment
    -- (for_bills). A named bill that is no longer live is skipped.
    FOREACH v_bill IN ARRAY (CASE WHEN pay.for_sale_id IS NOT NULL THEN ARRAY[pay.for_sale_id] ELSE ARRAY[]::text[] END
                             || COALESCE(pay.for_bills, ARRAY[]::text[])) LOOP
      EXIT WHEN v_left <= 0;
      i := array_position(v_ids, v_bill);
      CONTINUE WHEN i IS NULL;
      v_take := LEAST(v_left, v_total[i] - v_base[i] - v_new[i]);
      CONTINUE WHEN v_take <= 0;
      v_new[i] := v_new[i] + v_take;
      v_left   := v_left - v_take;
      IF EXISTS (SELECT 1 FROM jsonb_array_elements(v_alloc) e WHERE e->>'sale_id' = v_ids[i]) THEN
        SELECT COALESCE(jsonb_agg(CASE WHEN e->>'sale_id' = v_ids[i]
                 THEN jsonb_build_object('sale_id', v_ids[i], 'amount', (e->>'amount')::numeric + v_take)
                 ELSE e END), '[]'::jsonb)
          INTO v_alloc FROM jsonb_array_elements(v_alloc) e;
      ELSE
        v_alloc := v_alloc || jsonb_build_object('sale_id', v_ids[i], 'amount', v_take);
      END IF;
    END LOOP;

    FOR i IN 1..v_n LOOP
      EXIT WHEN v_left <= 0;
      v_take := LEAST(v_left, v_total[i] - v_base[i] - v_new[i]);
      CONTINUE WHEN v_take <= 0;
      v_new[i] := v_new[i] + v_take;
      v_left   := v_left - v_take;
      -- One entry per bill: a pinned bill topped up again merges.
      IF EXISTS (SELECT 1 FROM jsonb_array_elements(v_alloc) e WHERE e->>'sale_id' = v_ids[i]) THEN
        SELECT COALESCE(jsonb_agg(CASE WHEN e->>'sale_id' = v_ids[i]
                 THEN jsonb_build_object('sale_id', v_ids[i], 'amount', (e->>'amount')::numeric + v_take)
                 ELSE e END), '[]'::jsonb)
          INTO v_alloc FROM jsonb_array_elements(v_alloc) e;
      ELSE
        v_alloc := v_alloc || jsonb_build_object('sale_id', v_ids[i], 'amount', v_take);
      END IF;
    END LOOP;

    IF pay.allocated_to IS DISTINCT FROM v_alloc THEN
      UPDATE public.client_payments
         SET allocated_to = v_alloc
       WHERE id = pay.id AND tenant_id = p_tenant_id;
    END IF;
  END LOOP;

  -- 3. Write the bills that change.
  FOR i IN 1..v_n LOOP
    v_target := v_base[i] + v_new[i];
    IF v_credit[i] THEN
      v_tstatus := CASE WHEN v_target >= v_total[i] THEN 'PAID'
                        WHEN v_target > 0 THEN 'PARTIAL' ELSE 'UNPAID' END;
    ELSIF v_new[i] = 0 AND v_rpaid[i] = 0 THEN
      CONTINUE;  -- a non-credit bill no receipt touches: never written here
    ELSE
      v_tstatus := CASE WHEN v_target >= v_total[i] THEN 'PAID'
                        WHEN v_target > 0 THEN 'PARTIAL' ELSE 'UNPAID' END;
    END IF;

    IF v_paid[i] IS DISTINCT FROM v_target
       OR v_status[i] IS DISTINCT FROM v_tstatus
       OR v_rpaid[i] IS DISTINCT FROM v_new[i] THEN
      UPDATE public.sales
         SET "paidAmount" = v_target, "paymentStatus" = v_tstatus, receipt_paid = v_new[i]
       WHERE id = v_ids[i] AND tenant_id = p_tenant_id;
    END IF;

    -- The bill's invoices carry its paid amount too: the automatic one
    -- ('INV-' || bill) as before, and a live GST invoice issued for it.
    UPDATE public.invoices
       SET paid_amount = v_target, payment_status = v_tstatus
     WHERE tenant_id = p_tenant_id
       AND (id = 'INV-' || v_ids[i] OR (sale_id = v_ids[i] AND deleted_at IS NULL))
       AND (paid_amount IS DISTINCT FROM v_target OR payment_status IS DISTINCT FROM v_tstatus);
  END LOOP;

  -- 4. A voided or deleted bill gives its receipt money back (the receipts
  --    above have already re-spread it). Its own money and status stay.
  UPDATE public.sales s
     SET "paidAmount" = GREATEST(0, COALESCE(s."paidAmount", 0) - s.receipt_paid),
         receipt_paid = 0
   WHERE s.tenant_id = p_tenant_id
     AND s."shopId"  = p_client_id
     AND s.receipt_paid <> 0
     AND (s.deleted_at IS NOT NULL OR s.voided_at IS NOT NULL);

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
