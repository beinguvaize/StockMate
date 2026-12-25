CREATE OR REPLACE FUNCTION public.settle_client_payment(p_id text, p_tenant_id uuid, p_client_id text, p_amount numeric, p_date date, p_method text DEFAULT 'CASH'::text, p_notes text DEFAULT NULL::text, p_recorded_by text DEFAULT NULL::text, p_bills text[] DEFAULT NULL::text[])
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- collections_are_receipts (20270132)
DECLARE
  v_alloc     jsonb;
  v_allocated numeric := 0;
  v_amount    numeric;
  v_bills     text[] := ARRAY[]::text[];
  v_raw       text;
  v_sale_id   text;
  v_sale      record;
BEGIN
  IF NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Access denied';
  END IF;

  IF UPPER(COALESCE(p_method, '')) IN ('CREDIT', 'CREDIT_SALE', 'UDHAAR') THEN
    RAISE EXCEPTION 'Choose how the money was paid (Cash, UPI or Bank). "%" is not a payment method.', p_method
      USING ERRCODE = '22023';
  END IF;

  -- A resend of the same op id (desktop outbox, phone queue) records nothing
  -- and answers with the receipt the first call wrote.
  INSERT INTO public.processed_ops (fn, op_id, tenant_id)
  VALUES ('settle_client_payment', p_id, p_tenant_id)
  ON CONFLICT DO NOTHING;
  IF NOT FOUND THEN
    SELECT amount, allocated_to INTO v_amount, v_alloc
      FROM public.client_payments
     WHERE id = p_id AND tenant_id = p_tenant_id AND deleted_at IS NULL;
    IF NOT FOUND THEN
      RETURN jsonb_build_object('duplicate', true, 'allocated', 0, 'unallocated', 0, 'cash_sale_portion', 0, 'payment_row_amount', 0);
    END IF;
    SELECT COALESCE(SUM((e->>'amount')::numeric), 0) INTO v_allocated
      FROM jsonb_array_elements(COALESCE(v_alloc, '[]'::jsonb)) e;
    RETURN jsonb_build_object(
      'duplicate',          true,
      'allocated',          v_allocated,
      'unallocated',        v_amount - v_allocated,
      'cash_sale_portion',  0,
      'payment_row_amount', v_amount,
      'payment_id',         p_id,
      'on_bills',           COALESCE(v_alloc, '[]'::jsonb)
    );
  END IF;

  IF p_amount IS NULL OR p_amount <= 0 THEN
    RAISE EXCEPTION 'amount must be positive';
  END IF;

  -- The ticked bills, resolved to bills of this client, in order, once each.
  FOREACH v_raw IN ARRAY COALESCE(p_bills, ARRAY[]::text[]) LOOP
    CONTINUE WHEN NULLIF(TRIM(v_raw), '') IS NULL;
    v_sale_id := CASE WHEN v_raw LIKE 'SALE:%' THEN substr(v_raw, 6) ELSE v_raw END;
    SELECT s.id, s."shopId", s.deleted_at, s.voided_at INTO v_sale
      FROM public.sales s WHERE s.id = v_sale_id AND s.tenant_id = p_tenant_id;
    IF NOT FOUND THEN
      SELECT i.sale_id INTO v_sale_id
        FROM public.invoices i
       WHERE i.id = v_raw AND i.tenant_id = p_tenant_id AND i.deleted_at IS NULL;
      IF NOT FOUND THEN
        RAISE EXCEPTION USING ERRCODE = '22023',
          MESSAGE = format('Bill %s was not found in this shop. Refresh the list and tick the bills again.', v_raw),
          HINT = 'BILL_NOT_FOUND';
      END IF;
      IF v_sale_id IS NULL THEN
        RAISE EXCEPTION USING ERRCODE = '22023',
          MESSAGE = format('Invoice %s has no bill behind it, so a payment cannot be put on it. Collect without ticking it.', v_raw),
          HINT = 'INVOICE_HAS_NO_BILL';
      END IF;
      SELECT s.id, s."shopId", s.deleted_at, s.voided_at INTO v_sale
        FROM public.sales s WHERE s.id = v_sale_id AND s.tenant_id = p_tenant_id;
      IF NOT FOUND THEN
        RAISE EXCEPTION USING ERRCODE = '22023',
          MESSAGE = format('Bill %s was not found in this shop. Refresh the list and tick the bills again.', v_raw),
          HINT = 'BILL_NOT_FOUND';
      END IF;
    END IF;
    IF v_sale."shopId" IS DISTINCT FROM p_client_id THEN
      RAISE EXCEPTION USING ERRCODE = '22023',
        MESSAGE = format('Bill %s belongs to another client. Refresh the list and tick the bills again.', v_raw),
        HINT = 'BILL_OF_ANOTHER_CLIENT';
    END IF;
    IF v_sale.deleted_at IS NOT NULL OR v_sale.voided_at IS NOT NULL THEN
      RAISE EXCEPTION USING ERRCODE = '22023',
        MESSAGE = format('Bill %s was voided or deleted. Refresh the list and tick the bills again.', v_raw),
        HINT = 'BILL_NOT_LIVE';
    END IF;
    IF NOT (v_sale.id = ANY (v_bills)) THEN
      v_bills := v_bills || v_sale.id;
    END IF;
  END LOOP;

  -- One receipt for everything received. Its triggers post the cash book and
  -- the journal once, and the replay spreads it: the ticked bills first, in
  -- order, then the client's open bills oldest first; what is left is an
  -- advance.
  INSERT INTO public.client_payments
    (id, tenant_id, client_id, amount, date, payment_method, notes, recorded_by, allocated_to, for_bills)
  VALUES
    (p_id, p_tenant_id, p_client_id, p_amount, p_date, p_method, p_notes, p_recorded_by, '[]'::jsonb,
     NULLIF(v_bills, ARRAY[]::text[]))
  ON CONFLICT (id) DO NOTHING;

  SELECT allocated_to INTO v_alloc
    FROM public.client_payments
   WHERE id = p_id AND tenant_id = p_tenant_id;

  SELECT COALESCE(SUM((e->>'amount')::numeric), 0) INTO v_allocated
    FROM jsonb_array_elements(COALESCE(v_alloc, '[]'::jsonb)) e;

  -- Reminders and aging read when a bill last saw money. As before, only the
  -- non-credit bills the money went to (a credit bill never got it).
  UPDATE public.sales
     SET "lastPaymentDate" = p_date
   WHERE tenant_id = p_tenant_id
     AND id IN (SELECT e->>'sale_id' FROM jsonb_array_elements(COALESCE(v_alloc, '[]'::jsonb)) e)
     AND "paymentMethod" IS DISTINCT FROM 'CREDIT'
     AND "lastPaymentDate" IS DISTINCT FROM p_date::text;

  -- Same keys as before. cash_sale_portion + payment_row_amount is still
  -- the whole amount (an installed phone adds the two); no money is put on a
  -- bill outside the receipt any more.
  RETURN jsonb_build_object(
    'allocated',          v_allocated,
    'unallocated',        p_amount - v_allocated,
    'cash_sale_portion',  0,
    'payment_row_amount', p_amount,
    'payment_id',         p_id,
    'on_bills',           COALESCE(v_alloc, '[]'::jsonb)
  );
END $function$
