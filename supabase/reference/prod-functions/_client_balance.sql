CREATE OR REPLACE FUNCTION public._client_balance(p_tenant_id uuid, p_client_id text)
 RETURNS numeric
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- collections_are_receipts (20270132)
-- return_credit_in_client_balance (20270102)
DECLARE
  v_owed    numeric;
  v_pool    numeric;
  v_alloc   numeric;
  v_ralloc  numeric;
  v_returns numeric;
  v_refunds numeric;
BEGIN
  IF p_client_id IS NULL OR p_tenant_id IS NULL THEN RETURN NULL; END IF;

  -- Dues: unpaid remainder across ALL active sales.
  SELECT COALESCE(SUM(GREATEST(0,
              COALESCE(s."totalAmount",0) - COALESCE(s."paidAmount",0))), 0)
    INTO v_owed
  FROM public.sales s
  WHERE s.tenant_id = p_tenant_id
    AND s."shopId"  = p_client_id
    AND s.deleted_at IS NULL
    AND s.voided_at  IS NULL
    AND UPPER(COALESCE(s."paymentStatus",'')) IN ('UNPAID','PARTIAL','PENDING','CREDIT');

  -- Advance: payment pool not yet consumed by bills.
  SELECT COALESCE(SUM(amount), 0) INTO v_pool
  FROM public.client_payments
  WHERE tenant_id = p_tenant_id AND client_id = p_client_id AND deleted_at IS NULL;

  SELECT COALESCE(SUM(LEAST(COALESCE(s."paidAmount",0), COALESCE(s."totalAmount",0))), 0)
    INTO v_alloc
  FROM public.sales s
  WHERE s.tenant_id = p_tenant_id
    AND s."shopId"  = p_client_id
    AND s."paymentMethod" = 'CREDIT'
    AND s.deleted_at IS NULL
    AND s.voided_at  IS NULL;

  -- What new receipts put on non-credit bills (0 before 20270132).
  SELECT COALESCE(SUM(s.receipt_paid), 0)
    INTO v_ralloc
  FROM public.sales s
  WHERE s.tenant_id = p_tenant_id
    AND s."shopId"  = p_client_id
    AND s."paymentMethod" IS DISTINCT FROM 'CREDIT'
    AND s.receipt_paid <> 0
    AND s.deleted_at IS NULL
    AND s.voided_at  IS NULL;

  -- Return credit: returns booked to this client's account (the GL credits
  -- Receivables for them), not deleted, whose bill -- if they name one -- is
  -- still live. A voided or deleted bill already left the balance whole.
  SELECT COALESCE(SUM(COALESCE(r.total_amount, 0)), 0)
    INTO v_returns
  FROM public.sales_returns r
  LEFT JOIN public.sales s ON s.id = r.sale_id AND s.tenant_id = r.tenant_id
  WHERE r.tenant_id = p_tenant_id
    AND r.client_id = p_client_id
    AND r.deleted_at IS NULL
    AND (s.id IS NULL OR (s.deleted_at IS NULL AND s.voided_at IS NULL));

  -- client_refund_postings (20270187): money paid back to the customer
  -- (Cash / UPI / Bank) uses up their credit, so it moves the balance back
  -- toward zero. Live refunds only; a deleted refund gives the credit back.
  SELECT COALESCE(SUM(COALESCE(f.amount, 0)), 0)
    INTO v_refunds
  FROM public.client_refunds f
  WHERE f.tenant_id = p_tenant_id
    AND f.client_id = p_client_id
    AND f.deleted_at IS NULL;

  RETURN ROUND(v_owed - GREATEST(0, v_pool - v_alloc - v_ralloc) - v_returns + v_refunds, 2);
END;
$function$
