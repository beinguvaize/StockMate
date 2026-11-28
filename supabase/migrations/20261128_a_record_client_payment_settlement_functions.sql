-- History: the client-payment settlement functions as production runs them
-- ============================================================================
--
-- Recorded from the production catalog (pg_get_functiondef, proacl,
-- provolatile, prosecdef, proconfig, pg_get_triggerdef) on 28 Nov 2026.
-- Nothing here changes production; it lets a fresh database (and dev) match
-- it. Idempotent: CREATE OR REPLACE, then grants set exactly.
--
-- Dev had drifted: no _fifo_replay_client_payments, an older
-- _recalc_outstanding_for_client (no advance), a trigger function that only
-- recalculated (not SECURITY DEFINER) and settle_client_payment open to anon.
--
-- current_tenant_id, is_global_admin and is_restoring are called too; their
-- production bodies match dev apart from whitespace and are not repeated.

-- ---------------------------------------------------------------------------
-- _recalc_outstanding_for_client  (VOLATILE, SECURITY DEFINER, no search_path)
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public._recalc_outstanding_for_client(p_tenant_id uuid, p_client_id text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
DECLARE
  v_owed numeric;
  v_pool numeric;
  v_alloc numeric;
  v_surplus numeric;
BEGIN
  IF p_client_id IS NULL OR p_tenant_id IS NULL THEN RETURN; END IF;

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

  -- Advance: payment pool not yet consumed by credit sales. The FIFO
  -- replay allocates the pool across credit sales; whatever is left over
  -- is money the client has paid beyond their bills. It must show as a
  -- NEGATIVE outstanding (advance) instead of being clamped to 0 and
  -- silently invisible.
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

  v_surplus := GREATEST(0, v_pool - v_alloc);

  UPDATE public.clients
    SET outstanding_balance = ROUND(v_owed - v_surplus, 2)
    WHERE id = p_client_id AND tenant_id = p_tenant_id;
END;
$function$;

ALTER FUNCTION public._recalc_outstanding_for_client(uuid, text) VOLATILE;
REVOKE ALL ON FUNCTION public._recalc_outstanding_for_client(uuid, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._recalc_outstanding_for_client(uuid, text) TO service_role;

-- ---------------------------------------------------------------------------
-- _fifo_replay_client_payments  (VOLATILE, SECURITY DEFINER, no search_path)
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public._fifo_replay_client_payments(p_tenant_id uuid, p_client_id text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
DECLARE
  sale_rec     RECORD;
  v_pool       NUMERIC;
  v_alloc      NUMERIC;
  v_new_status TEXT;
BEGIN
  IF p_client_id IS NULL OR p_tenant_id IS NULL THEN RETURN; END IF;

  -- 1. Reset all CREDIT sales → UNPAID / paidAmount=0.
  UPDATE public.sales
  SET "paidAmount" = 0, "paymentStatus" = 'UNPAID'
  WHERE tenant_id = p_tenant_id
    AND "shopId"  = p_client_id
    AND "paymentMethod" = 'CREDIT'
    AND deleted_at IS NULL
    AND voided_at  IS NULL;

  UPDATE public.invoices i
  SET paid_amount = 0, payment_status = 'UNPAID'
  FROM public.sales s
  WHERE i.id         = 'INV-' || s.id
    AND i.tenant_id  = p_tenant_id
    AND s.tenant_id  = p_tenant_id
    AND s."shopId"   = p_client_id
    AND s."paymentMethod" = 'CREDIT'
    AND s.deleted_at IS NULL;

  -- 2. Pool = sum of all active (non-deleted) payments for this client.
  SELECT COALESCE(SUM(amount), 0) INTO v_pool
  FROM public.client_payments
  WHERE tenant_id = p_tenant_id
    AND client_id = p_client_id
    AND deleted_at IS NULL;

  -- 3. FIFO across oldest credit sales first.
  IF v_pool > 0 THEN
    FOR sale_rec IN
      SELECT id, "totalAmount"
      FROM public.sales
      WHERE tenant_id = p_tenant_id
        AND "shopId"  = p_client_id
        AND "paymentMethod" = 'CREDIT'
        AND deleted_at IS NULL
        AND voided_at  IS NULL
      ORDER BY date ASC, created_at ASC
    LOOP
      EXIT WHEN v_pool <= 0;
      v_alloc      := LEAST(v_pool, sale_rec."totalAmount");
      v_new_status := CASE WHEN v_alloc >= sale_rec."totalAmount" THEN 'PAID' ELSE 'PARTIAL' END;

      UPDATE public.sales
      SET "paidAmount" = v_alloc, "paymentStatus" = v_new_status
      WHERE id = sale_rec.id AND tenant_id = p_tenant_id;

      UPDATE public.invoices
      SET paid_amount = v_alloc, payment_status = v_new_status
      WHERE id = 'INV-' || sale_rec.id AND tenant_id = p_tenant_id;

      v_pool := v_pool - v_alloc;
    END LOOP;
  END IF;

  -- 4. Recompute clients.outstanding_balance.
  PERFORM public._recalc_outstanding_for_client(p_tenant_id, p_client_id);
END;
$function$;

ALTER FUNCTION public._fifo_replay_client_payments(uuid, text) VOLATILE;
REVOKE ALL ON FUNCTION public._fifo_replay_client_payments(uuid, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._fifo_replay_client_payments(uuid, text) TO service_role;

-- ---------------------------------------------------------------------------
-- _trg_payments_recalc_outstanding  (VOLATILE, SECURITY DEFINER, no search_path)
-- Production grants: PUBLIC, anon, authenticated, service_role (the defaults).
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public._trg_payments_recalc_outstanding()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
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
$function$;

ALTER FUNCTION public._trg_payments_recalc_outstanding() VOLATILE SECURITY DEFINER;
GRANT EXECUTE ON FUNCTION public._trg_payments_recalc_outstanding() TO PUBLIC, anon, authenticated, service_role;

DROP TRIGGER IF EXISTS trg_payments_outstanding ON public.client_payments;
CREATE TRIGGER trg_payments_outstanding AFTER INSERT OR DELETE OR UPDATE ON public.client_payments FOR EACH ROW EXECUTE FUNCTION _trg_payments_recalc_outstanding();

-- ---------------------------------------------------------------------------
-- settle_sale_payment  (VOLATILE, SECURITY DEFINER, search_path=public)
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.settle_sale_payment(p_sale_id text, p_amount numeric, p_tenant_id uuid, p_method text DEFAULT NULL::text, p_date date DEFAULT NULL::date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_sale   record;
  v_total  numeric;
  v_paid   numeric;
  v_status text;
  v_method text := NULLIF(UPPER(TRIM(COALESCE(p_method, ''))), '');
  v_when   date := COALESCE(p_date, (now() AT TIME ZONE 'Asia/Kolkata')::date);
BEGIN
  IF p_tenant_id <> public.current_tenant_id() AND NOT public.is_global_admin() THEN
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

  SELECT * INTO v_sale
    FROM public.sales
   WHERE id = p_sale_id AND tenant_id = p_tenant_id
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Sale % not found for tenant %', p_sale_id, p_tenant_id;
  END IF;

  v_total := ROUND(COALESCE(v_sale."totalAmount", 0)::numeric, 2);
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
    'method',      v_method
  );
END;
$function$;

ALTER FUNCTION public.settle_sale_payment(text, numeric, uuid, text, date) VOLATILE;
REVOKE ALL ON FUNCTION public.settle_sale_payment(text, numeric, uuid, text, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.settle_sale_payment(text, numeric, uuid, text, date) TO authenticated, service_role;

-- ---------------------------------------------------------------------------
-- settle_client_payment  (VOLATILE, SECURITY DEFINER, search_path=public)
-- Body as production runs it before 20261128_b.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.settle_client_payment(p_id text, p_tenant_id uuid, p_client_id text, p_amount numeric, p_date date, p_method text DEFAULT 'CASH'::text, p_notes text DEFAULT NULL::text, p_recorded_by text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_remaining numeric := p_amount;
  v_sale RECORD;
  v_alloc numeric;
  v_new_paid numeric;
  v_new_status text;
  v_noncredit_alloc numeric := 0;
  v_payment_amount numeric;
BEGIN
  IF p_tenant_id <> public.current_tenant_id() AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Access denied';
  END IF;

  IF UPPER(COALESCE(p_method, '')) IN ('CREDIT', 'CREDIT_SALE', 'UDHAAR') THEN
    RAISE EXCEPTION 'Choose how the money was paid (Cash, UPI or Bank). "%" is not a payment method.', p_method
      USING ERRCODE = '22023';
  END IF;

  INSERT INTO public.processed_ops (fn, op_id, tenant_id)
  VALUES ('settle_client_payment', p_id, p_tenant_id)
  ON CONFLICT DO NOTHING;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('duplicate', true, 'allocated', 0, 'unallocated', 0, 'cash_sale_portion', 0, 'payment_row_amount', 0);
  END IF;

  IF p_amount IS NULL OR p_amount <= 0 THEN
    RAISE EXCEPTION 'amount must be positive';
  END IF;

  PERFORM set_config('app.collection_method',
                     COALESCE(NULLIF(UPPER(TRIM(COALESCE(p_method, ''))), ''), ''), true);

  FOR v_sale IN
    SELECT id, "totalAmount", COALESCE("paidAmount", 0) AS paid,
           UPPER(COALESCE("paymentMethod",'CASH')) AS method
    FROM sales
    WHERE tenant_id = p_tenant_id
      AND "customerInfo"->>'id' = p_client_id
      AND "paymentStatus" IN ('UNPAID', 'PARTIAL', 'PENDING')
      AND deleted_at IS NULL
      AND voided_at IS NULL
    ORDER BY date ASC, created_at ASC
  LOOP
    EXIT WHEN v_remaining <= 0;
    v_alloc := LEAST(v_remaining, v_sale."totalAmount" - v_sale.paid);
    CONTINUE WHEN v_alloc <= 0;

    IF v_sale.method = 'CREDIT' THEN
      v_remaining := v_remaining - v_alloc;
      CONTINUE;
    END IF;

    v_new_paid := v_sale.paid + v_alloc;
    v_new_status := CASE WHEN v_new_paid >= v_sale."totalAmount" THEN 'PAID' ELSE 'PARTIAL' END;

    UPDATE sales
       SET "paymentStatus" = v_new_status,
           "paidAmount"    = v_new_paid,
           "lastPaymentDate" = p_date
     WHERE id = v_sale.id AND tenant_id = p_tenant_id;

    UPDATE invoices
       SET payment_status = v_new_status, paid_amount = v_new_paid
     WHERE id = 'INV-' || v_sale.id AND tenant_id = p_tenant_id;

    v_noncredit_alloc := v_noncredit_alloc + v_alloc;
    v_remaining := v_remaining - v_alloc;
  END LOOP;

  PERFORM set_config('app.collection_method', '', true);

  v_payment_amount := p_amount - v_noncredit_alloc;
  IF v_payment_amount > 0 THEN
    INSERT INTO client_payments (id, tenant_id, client_id, amount, date, payment_method, notes, recorded_by)
    VALUES (p_id, p_tenant_id, p_client_id, v_payment_amount, p_date, p_method, p_notes, p_recorded_by)
    ON CONFLICT (id) DO NOTHING;
  END IF;

  RETURN jsonb_build_object(
    'allocated', p_amount - v_remaining,
    'unallocated', v_remaining,
    'cash_sale_portion', v_noncredit_alloc,
    'payment_row_amount', GREATEST(0, v_payment_amount)
  );
END $function$;

ALTER FUNCTION public.settle_client_payment(text, uuid, text, numeric, date, text, text, text) VOLATILE;
REVOKE ALL ON FUNCTION public.settle_client_payment(text, uuid, text, numeric, date, text, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.settle_client_payment(text, uuid, text, numeric, date, text, text, text) TO authenticated, service_role;
