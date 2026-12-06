-- settle_sale_payment: a resent payment is recorded once
-- ============================================================================
--
-- The fault (captured production text, md5 8f70aed05569e114e8bd0fa16b738015,
-- fixture money-12-FAULT-settle-sale-payment-resend-records-twice):
--
--   On a live CREDIT bill of a real client every call inserts a client
--   payment 'CP-<sale>-<random>'. Nothing marks a call as done, so a retry
--   after a dropped response records the money twice (capped at what the bill
--   still owes). On a cash/UPI/bank bill every call adds p_amount to
--   paidAmount again, with the same result.
--
-- The fix:
--
--   * New optional last parameter p_op_id text DEFAULT NULL. A caller that
--     sends one id per payment the cashier made gets the processed_ops guard
--     settle_client_payment and settle_supplier_payment already use: the first
--     call claims ('settle_sale_payment', '<tenant>:<op id>'); a resend finds
--     the claim, writes nothing, and returns the bill as it now stands with
--     "duplicate": true (and, on a credit bill, the first call's payment id and
--     the amount it recorded).
--   * With an op id the credit payment id is derived from it, not random:
--     'CP-<sale>-' || first 10 hex of md5('<tenant>:<op id>'). The client_payments
--     primary key is then a second guard behind processed_ops.
--   * Without p_op_id (every web, desktop and offline-queue call made before
--     this ships) the function behaves exactly as before, including the
--     random id. The server cannot tell such a resend from a second real
--     payment of the same amount, so those calls stay unprotected; the web
--     app sends an op id from the release that follows this migration.
--   * Nothing else changes: same checks, same messages, same branches, same
--     SECURITY DEFINER and search_path.
--
-- Signature: adding a parameter makes a new overload, so the old 5-argument
-- signature is dropped in this same migration (house rule). The grants and the
-- owner are copied from the old function to the new one as they are on the
-- database this runs on, and asserted equal afterwards.
--
-- Safety: aborts unless the live definition is byte-for-byte the captured one
-- (supabase/reference/prod-functions/settle_sale_payment.sql), so a body that
-- changed since 5 Dec 2026 is never overwritten blind.

DO $chk$
DECLARE
  v_md5 text;
BEGIN
  SELECT md5(pg_get_functiondef(p.oid)) INTO v_md5
    FROM pg_proc p
   WHERE p.oid = 'public.settle_sale_payment(text,numeric,uuid,text,date)'::regprocedure;
  IF v_md5 IS DISTINCT FROM '8f70aed05569e114e8bd0fa16b738015' THEN
    RAISE EXCEPTION 'settle_sale_payment is not the captured definition (md5 %): re-capture and re-test before applying', v_md5;
  END IF;
  IF (SELECT count(*) FROM pg_proc
       WHERE proname = 'settle_sale_payment' AND pronamespace = 'public'::regnamespace) <> 1 THEN
    RAISE EXCEPTION 'settle_sale_payment has more than one signature: resolve that first';
  END IF;
END
$chk$;

CREATE TEMP TABLE _keep_settle_sale_payment AS
SELECT p.proacl, pg_get_userbyid(p.proowner) AS owner
  FROM pg_proc p
 WHERE p.oid = 'public.settle_sale_payment(text,numeric,uuid,text,date)'::regprocedure;

DROP FUNCTION public.settle_sale_payment(text, numeric, uuid, text, date);

CREATE FUNCTION public.settle_sale_payment(p_sale_id text, p_amount numeric, p_tenant_id uuid, p_method text DEFAULT NULL::text, p_date date DEFAULT NULL::date, p_op_id text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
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
  v_dup    boolean := false;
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

  SELECT * INTO v_sale
    FROM public.sales
   WHERE id = p_sale_id AND tenant_id = p_tenant_id
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Sale % not found for tenant %', p_sale_id, p_tenant_id;
  END IF;

  v_total := ROUND(COALESCE(v_sale."totalAmount", 0)::numeric, 2);

  v_credit := v_sale."paymentMethod" = 'CREDIT'
     AND v_sale."shopId" IS NOT NULL
     AND v_sale.deleted_at IS NULL
     AND v_sale.voided_at IS NULL
     AND EXISTS (SELECT 1 FROM public.clients c
                  WHERE c.id = v_sale."shopId" AND c.tenant_id = p_tenant_id);

  -- A resend: the bill as it stands now, and what the first call recorded.
  IF v_dup THEN
    v_paid := ROUND(COALESCE(v_sale."paidAmount", 0)::numeric, 2);
    IF v_credit THEN
      v_pay_id := 'CP-' || p_sale_id || '-' || substr(md5(p_tenant_id::text || ':' || p_op_id), 1, 10);
      SELECT cp.amount INTO v_take
        FROM public.client_payments cp
       WHERE cp.id = v_pay_id AND cp.tenant_id = p_tenant_id;
      IF NOT FOUND THEN
        v_take := 0;
        v_pay_id := NULL;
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
    RETURN jsonb_build_object(
      'sale_id',     p_sale_id,
      'paid_amount', v_paid,
      'outstanding', v_total - v_paid,
      'status',      v_sale."paymentStatus",
      'method',      v_method,
      'duplicate',   true
    );
  END IF;

  -- A live credit bill of a real client: the money is a client payment. The
  -- replay its trigger runs is the only writer of a credit bill's paid amount
  -- (oldest bill first), so a direct write here would be wiped by the next
  -- payment. Capped at what this bill still owes, as before.
  IF v_credit THEN
    v_take := LEAST(ROUND(p_amount::numeric, 2),
                    GREATEST(0, v_total - ROUND(COALESCE(v_sale."paidAmount", 0)::numeric, 2)));
    IF v_take > 0 THEN
      -- From the op id when there is one, so the same payment always gets
      -- the same id; random otherwise, as before.
      v_pay_id := 'CP-' || p_sale_id || '-' ||
                  CASE WHEN p_op_id IS NOT NULL
                       THEN substr(md5(p_tenant_id::text || ':' || p_op_id), 1, 10)
                       ELSE substr(md5(gen_random_uuid()::text), 1, 10) END;
      INSERT INTO public.client_payments
        (id, tenant_id, client_id, amount, date, payment_method, notes, recorded_by)
      VALUES
        (v_pay_id, p_tenant_id, v_sale."shopId", v_take, v_when::text,
         COALESCE(v_method, 'CASH'), 'Payment on bill ' || p_sale_id, (auth.uid())::text);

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

-- Same owner and the same grants as the function it replaces, read from this
-- database rather than typed, then asserted equal.
DO $acl$
DECLARE
  k   record;
  g   record;
  fn  constant text := 'public.settle_sale_payment(text,numeric,uuid,text,date,text)';
BEGIN
  SELECT * INTO k FROM _keep_settle_sale_payment;
  EXECUTE format('ALTER FUNCTION %s OWNER TO %I', fn, k.owner);
  EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC', fn);
  FOR g IN SELECT DISTINCT a.grantee FROM pg_proc p, aclexplode(p.proacl) a
            WHERE p.oid = fn::regprocedure AND a.grantee <> 0 AND a.grantee <> p.proowner LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM %I', fn, pg_get_userbyid(g.grantee));
  END LOOP;
  IF k.proacl IS NULL THEN
    EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO PUBLIC', fn);   -- the built-in default
  ELSE
    FOR g IN SELECT * FROM aclexplode(k.proacl) a
              WHERE a.privilege_type = 'EXECUTE' AND a.grantee <> (SELECT oid FROM pg_roles WHERE rolname = k.owner) LOOP
      EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO %s%s', fn,
                     CASE WHEN g.grantee = 0 THEN 'PUBLIC' ELSE quote_ident(pg_get_userbyid(g.grantee)) END,
                     CASE WHEN g.is_grantable THEN ' WITH GRANT OPTION' ELSE '' END);
    END LOOP;
  END IF;
  IF EXISTS (
    (SELECT a.grantee, a.privilege_type, a.is_grantable
       FROM aclexplode(COALESCE(k.proacl, acldefault('f', (SELECT oid FROM pg_roles WHERE rolname = k.owner)))) a)
    EXCEPT
    (SELECT a.grantee, a.privilege_type, a.is_grantable
       FROM pg_proc p, aclexplode(COALESCE(p.proacl, acldefault('f', p.proowner))) a WHERE p.oid = fn::regprocedure)
  ) OR EXISTS (
    (SELECT a.grantee, a.privilege_type, a.is_grantable
       FROM pg_proc p, aclexplode(COALESCE(p.proacl, acldefault('f', p.proowner))) a WHERE p.oid = fn::regprocedure)
    EXCEPT
    (SELECT a.grantee, a.privilege_type, a.is_grantable
       FROM aclexplode(COALESCE(k.proacl, acldefault('f', (SELECT oid FROM pg_roles WHERE rolname = k.owner)))) a)
  ) THEN
    RAISE EXCEPTION 'settle_sale_payment: grants differ from the replaced function';
  END IF;
  IF (SELECT count(*) FROM pg_proc
       WHERE proname = 'settle_sale_payment' AND pronamespace = 'public'::regnamespace) <> 1 THEN
    RAISE EXCEPTION 'settle_sale_payment: more than one signature after the change';
  END IF;
END
$acl$;

DROP TABLE _keep_settle_sale_payment;

NOTIFY pgrst, 'reload schema';
