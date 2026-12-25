-- settle_sale_payment as 20270237 and 20270240 leave it (md5 0ab00c49d4f0f16022e273a5876e80a1), with the two
-- small functions of 20270237 it calls. For bill_already_paid_local.sh, which checks the md5: the two
-- migrations are in PRs of their own. Never apply this file to a shared database.
CREATE FUNCTION public._lock_client(p_tenant uuid, p_client text)
    RETURNS void LANGUAGE plpgsql SET search_path = '' AS $f$
    BEGIN
      IF p_tenant IS NULL OR p_client IS NULL THEN RETURN; END IF;
      IF NOT EXISTS (SELECT 1 FROM public.clients WHERE id = p_client AND tenant_id = p_tenant) THEN RETURN; END IF;
      PERFORM pg_advisory_xact_lock(hashtextextended('client:' || p_tenant::text || ':' || p_client, 0));
    END $f$;
CREATE FUNCTION public._lock_sale_client(p_sale_id text, p_tenant uuid)
    RETURNS boolean LANGUAGE plpgsql SET search_path = '' AS $f$
    DECLARE v_t uuid; v_c text;
    BEGIN
      IF p_sale_id IS NULL THEN RETURN true; END IF;
      SELECT s.tenant_id, s."shopId" INTO v_t, v_c FROM public.sales s
       WHERE s.id = p_sale_id AND (p_tenant IS NULL OR s.tenant_id = p_tenant);
      PERFORM public._lock_client(v_t, v_c);
      RETURN true;
    END $f$;
CREATE OR REPLACE FUNCTION public.settle_sale_payment(p_sale_id text, p_amount numeric, p_tenant_id uuid, p_method text DEFAULT NULL::text, p_date date DEFAULT NULL::date, p_op_id text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- collections_are_receipts (20270132)
-- credit_part_payment_is_a_payment (20270101)
-- settle_sale_payment_resend_guard (20270104)
DECLARE
  v_sale   record;
  v_total  numeric;
  v_paid   numeric;
  v_status text;
  v_method text := NULLIF(UPPER(TRIM(COALESCE(p_method, ''))), '');
  v_when   date := COALESCE(p_date, (now() AT TIME ZONE 'Asia/Kolkata')::date);
  v_take   numeric := 0;
  v_pay_id text;
  v_credit boolean;
  v_pinned boolean;
  v_dup    boolean := false;
BEGIN
  IF NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Access denied';
  END IF;
  IF p_amount IS NULL OR p_amount <= 0 THEN
    RAISE EXCEPTION 'Payment amount must be positive';
  END IF;
  IF v_method IN ('CREDIT', 'CREDIT_SALE', 'UDHAAR') THEN
    RAISE EXCEPTION 'Choose how the money was paid (Cash, UPI or Bank). "%" is not a payment method.', p_method
      USING ERRCODE = '22023';
  END IF;
  IF v_method IS NOT NULL AND v_method NOT IN ('CASH', 'UPI', 'BANK', 'CARD') THEN
    RAISE EXCEPTION 'Unknown payment method "%". Use Cash, UPI or Bank.', p_method
      USING ERRCODE = '22023';
  END IF;

  -- Resend guard. One op id per payment the cashier made: the first call
  -- claims it, a retry or a replay of the same id writes nothing. A call
  -- that fails rolls its claim back with everything else, so a refused
  -- payment can be sent again under the same id.
  IF p_op_id IS NOT NULL THEN
    INSERT INTO public.processed_ops (fn, op_id, tenant_id)
    VALUES ('settle_sale_payment', p_tenant_id::text || ':' || p_op_id, p_tenant_id)
    ON CONFLICT DO NOTHING;
    v_dup := NOT FOUND;
  END IF;

  -- client_lock_order (20270237): the bill's client first, then the bill row,
  -- the order edit_sale and the replay use (no lock inversion).
  IF NOT public._lock_sale_client(p_sale_id, p_tenant_id) THEN NULL; END IF;
  SELECT * INTO v_sale
    FROM public.sales
   WHERE id = p_sale_id AND tenant_id = p_tenant_id
   FOR UPDATE;
  -- 20270237: the client the locked row names (held already: no wait). An
  -- IF, not PERFORM: FOUND still says whether the bill was found.
  IF NOT public._lock_sale_client(p_sale_id, p_tenant_id) THEN NULL; END IF;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Sale % not found for tenant %', p_sale_id, p_tenant_id;
  END IF;

  v_total := ROUND(COALESCE(v_sale."totalAmount", 0)::numeric, 2);

  -- A live bill of a real client: the money is a client receipt.
  --   CREDIT bill (v_credit): an old-style receipt (credit bills, oldest
  --   first), as 20270101 made it.
  --   Any other bill (v_pinned): a receipt pinned to this bill; the replay
  --   puts it on this bill first.
  v_credit := v_sale."shopId" IS NOT NULL
     AND v_sale.deleted_at IS NULL
     AND v_sale.voided_at IS NULL
     AND EXISTS (SELECT 1 FROM public.clients c
                  WHERE c.id = v_sale."shopId" AND c.tenant_id = p_tenant_id);
  v_pinned := v_credit AND v_sale."paymentMethod" IS DISTINCT FROM 'CREDIT';
  v_credit := v_credit AND v_sale."paymentMethod" = 'CREDIT';

  -- A resend: the bill as it stands now, and what the first call recorded.
  -- Answered before the voided / deleted check below: the first call landed,
  -- whatever happened to the bill since.
  IF v_dup THEN
    v_paid := ROUND(COALESCE(v_sale."paidAmount", 0)::numeric, 2);
    v_pay_id := 'CP-' || p_sale_id || '-' || substr(md5(p_tenant_id::text || ':' || p_op_id), 1, 10);
    SELECT cp.amount INTO v_take
      FROM public.client_payments cp
     WHERE cp.id = v_pay_id AND cp.tenant_id = p_tenant_id;
    IF NOT FOUND THEN
      v_pay_id := NULL;
      IF v_credit OR v_pinned THEN
        v_take := 0;
      ELSE
        -- no_money_on_dead_bills (20270240): a walk-in payment is the
        -- collection row written in the transaction that claimed this op id
        -- (both stamped now()). NULL when there is none to read: a credit
        -- bill of no client, a bill that owed nothing, a deleted bill.
        SELECT SUM(a.amount) INTO v_take
          FROM public.processed_ops o
          JOIN public.account_transactions a
            ON a.tenant_id = p_tenant_id AND a.ref_type = 'SALE' AND a.ref_id = p_sale_id
           AND a.note = 'Collection on sale' AND a.created_at = o.claimed_at
         WHERE o.fn = 'settle_sale_payment' AND o.op_id = p_tenant_id::text || ':' || p_op_id;
      END IF;
    END IF;
    RETURN jsonb_build_object(
      'sale_id',     p_sale_id,
      'paid_amount', v_paid,
      'outstanding', v_total - v_paid,
      'status',      v_sale."paymentStatus",
      'method',      v_method,
      'recorded',    v_take,
      'payment_id',  v_pay_id,
      'duplicate',   true
    );
  END IF;

  -- no_money_on_dead_bills (20270240): nothing is recorded on a bill that is
  -- not live. The refusal rolls the op id back too, so the same payment can
  -- be sent again once the bill is restored.
  IF v_sale.deleted_at IS NOT NULL THEN
    RAISE EXCEPTION USING
      MESSAGE = 'This bill was deleted, so a payment cannot be recorded on it.',
      HINT    = 'BILL_DELETED';
  END IF;
  IF v_sale.voided_at IS NOT NULL THEN
    RAISE EXCEPTION USING
      MESSAGE = 'This bill is cancelled, so a payment cannot be recorded on it. Restore the bill first.',
      HINT    = 'BILL_VOIDED';
  END IF;

  -- The replay the receipt's trigger runs is the only writer of the bill's
  -- paid amount for receipt money, so a direct write here would be wiped by
  -- the next payment. Capped at what this bill still owes, as before.
  IF v_credit OR v_pinned THEN
    v_take := LEAST(ROUND(p_amount::numeric, 2),
                    GREATEST(0, v_total - ROUND(COALESCE(v_sale."paidAmount", 0)::numeric, 2)));
    -- A settled non-credit bill (PAID, COMPLETED, a legacy cash sale) that
    -- no receipt touches: the replay never puts receipt money on it, so
    -- there is nothing to take.
    IF v_pinned
       AND UPPER(COALESCE(v_sale."paymentStatus", '')) NOT IN ('UNPAID','PARTIAL','PENDING','CREDIT')
       AND COALESCE(v_sale.receipt_paid, 0) = 0 THEN
      v_take := 0;
    END IF;
    IF v_take > 0 THEN
      -- From the op id when there is one, so the same payment always gets
      -- the same id; random otherwise, as before.
      v_pay_id := 'CP-' || p_sale_id || '-' ||
                  CASE WHEN p_op_id IS NOT NULL
                       THEN substr(md5(p_tenant_id::text || ':' || p_op_id), 1, 10)
                       ELSE substr(md5(gen_random_uuid()::text), 1, 10) END;
      IF v_credit THEN
        INSERT INTO public.client_payments
          (id, tenant_id, client_id, amount, date, payment_method, notes, recorded_by)
        VALUES
          (v_pay_id, p_tenant_id, v_sale."shopId", v_take, v_when::text,
           COALESCE(v_method, 'CASH'), 'Payment on bill ' || p_sale_id, (auth.uid())::text);
      ELSE
        INSERT INTO public.client_payments
          (id, tenant_id, client_id, amount, date, payment_method, notes, recorded_by,
           allocated_to, for_sale_id)
        VALUES
          (v_pay_id, p_tenant_id, v_sale."shopId", v_take, v_when::text,
           COALESCE(v_method, UPPER(COALESCE(v_sale."paymentMethod", 'CASH'))),
           'Payment on bill ' || p_sale_id, (auth.uid())::text,
           '[]'::jsonb, p_sale_id);
      END IF;

      UPDATE public.sales
         SET "lastPaymentDate" = v_when::text
       WHERE id = p_sale_id AND tenant_id = p_tenant_id;
    END IF;

    SELECT ROUND(COALESCE("paidAmount", 0)::numeric, 2), "paymentStatus"
      INTO v_paid, v_status
      FROM public.sales
     WHERE id = p_sale_id AND tenant_id = p_tenant_id;

    RETURN jsonb_build_object(
      'sale_id',     p_sale_id,
      'paid_amount', v_paid,
      'outstanding', v_total - v_paid,
      'status',      v_status,
      'method',      v_method,
      'recorded',    v_take,
      'payment_id',  v_pay_id
    );
  END IF;

  -- A walk-in bill (no client record).
  v_paid  := ROUND((COALESCE(v_sale."paidAmount", 0) + p_amount)::numeric, 2);
  IF v_paid > v_total THEN
    v_paid := v_total;
  END IF;

  v_status := CASE
    WHEN v_paid >= v_total THEN 'PAID'
    WHEN v_paid > 0        THEN 'PARTIAL'
    ELSE 'UNPAID'
  END;

  PERFORM set_config('app.collection_method', COALESCE(v_method, ''), true);

  UPDATE public.sales
     SET "paidAmount"      = v_paid,
         "paymentStatus"   = v_status,
         "lastPaymentDate" = v_when::text
   WHERE id = p_sale_id AND tenant_id = p_tenant_id;

  PERFORM set_config('app.collection_method', '', true);

  UPDATE public.invoices
     SET payment_status = v_status, paid_amount = v_paid
   WHERE id = 'INV-' || p_sale_id AND tenant_id = p_tenant_id;

  RETURN jsonb_build_object(
    'sale_id',     p_sale_id,
    'paid_amount', v_paid,
    'outstanding', v_total - v_paid,
    'status',      v_status,
    'method',      v_method,
    'recorded',    v_paid - ROUND(COALESCE(v_sale."paidAmount", 0)::numeric, 2),  -- 20270240
    'payment_id',  NULL
  );
END;
$function$;
