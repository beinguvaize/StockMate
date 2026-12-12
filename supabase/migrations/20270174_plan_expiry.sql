-- 20270174_plan_expiry
-- ═══════════════════════════════════════════════════════════════════════════
-- A paid plan ends.
--
-- Until now nothing ended a plan bought online: tenants.plan_paid_until was
-- written by grant_paid_plan() and read by nobody, so one payment meant the
-- plan forever.
--
-- Decided at READ time, no scheduled job:
--   get_my_effective_plan() -> FREE once plan_paid_until is more than
--   7 days (grace) in the past. Every server-side plan decision goes through
--   it: has_module_access() (all plan_gate_* RLS policies, the payroll and
--   staff-advance guards), ai_usage_status(), and the ai-ask function.
--   tenants.plan is NOT rewritten, so a renewal restores it as it was.
--   plan_paid_until NULL (never paid online: trials, plans arranged by hand)
--   is exactly today's behaviour.
--
-- Renewal (grant_paid_plan): the same plan renewed before the end OR within
-- the 7 grace days runs on from the old end date; after grace, or for a
-- different plan, from now. It also brings an existing subscriptions row up
-- to date (status ACTIVE, period end), so the web's older billing banner and
-- the admin portal stop disagreeing with tenants.
--
-- Keep the 7 in step with PAID_GRACE_DAYS in src/lib/tenancy.js.
-- ═══════════════════════════════════════════════════════════════════════════

CREATE OR REPLACE FUNCTION public.get_my_effective_plan()
 RETURNS text
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  WITH t AS (
    SELECT plan, status, trial_end_date, plan_paid_until
      FROM public.tenants
     WHERE id = public.current_tenant_id()
     LIMIT 1
  ), k AS (
    SELECT t.*,
           CASE WHEN upper(coalesce(t.plan,'FREE'))
                     IN ('FREE','GROWTH','PRO','ENTERPRISE')
                THEN upper(t.plan) ELSE 'FREE' END AS known
      FROM t
  )
  SELECT CASE
    -- Paid online and lapsed past grace: Free until renewed.
    WHEN k.plan_paid_until IS NOT NULL
         AND now() > k.plan_paid_until + interval '7 days'
      THEN 'FREE'
    WHEN k.status IS DISTINCT FROM 'TRIAL' OR k.trial_end_date IS NULL
      THEN k.known
    WHEN now() > greatest(k.trial_end_date, timestamptz '2026-08-20T00:00:00Z')
                 + interval '7 days'
      THEN 'FREE'
    WHEN public.plan_rank('PRO') > public.plan_rank(k.known)
      THEN 'PRO'
    ELSE k.known
  END
  FROM k;
$function$;

CREATE OR REPLACE FUNCTION public.grant_paid_plan(
  p_razorpay_order_id   text,
  p_razorpay_payment_id text,
  p_amount_paise        integer,
  p_source              text,
  p_event_id            text DEFAULT NULL,
  p_payload             jsonb DEFAULT '{}'::jsonb,
  p_mode                text DEFAULT NULL,
  p_test_tenants        uuid[] DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_o      public.billing_orders%ROWTYPE;
  v_t      public.tenants%ROWTYPE;
  v_start  timestamptz;
  v_end    timestamptz;
  v_months integer;
BEGIN
  IF p_razorpay_order_id IS NULL OR p_razorpay_payment_id IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'missing_ids');
  END IF;

  -- Webhook retries: Razorpay's event id, the same table the subscription
  -- webhook uses.
  IF p_event_id IS NOT NULL THEN
    INSERT INTO public.billing_webhook_events (event_id, event_type, payload)
    VALUES (p_event_id, 'order:' || COALESCE(p_source, ''), p_payload)
    ON CONFLICT (event_id) DO NOTHING;
    IF NOT FOUND THEN
      RETURN jsonb_build_object('ok', true, 'duplicate', true);
    END IF;
  END IF;

  SELECT * INTO v_o FROM public.billing_orders
   WHERE razorpay_order_id = p_razorpay_order_id
   FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'unknown_order');
  END IF;

  IF v_o.status = 'paid' THEN
    -- The same payment again (verify after webhook, or the reverse): done.
    -- A different payment for an order already paid is not granted twice;
    -- it is reported so it can be refunded by hand.
    RETURN jsonb_build_object('ok', v_o.razorpay_payment_id = p_razorpay_payment_id,
      'duplicate', true,
      'reason', CASE WHEN v_o.razorpay_payment_id = p_razorpay_payment_id THEN NULL ELSE 'order_already_paid' END,
      'tenant_id', v_o.tenant_id, 'plan', v_o.plan, 'period_end', v_o.period_end);
  END IF;

  -- Test mode may only ever grant a listed shop, and a test order is never
  -- granted by live keys (or the reverse). Fail closed: no mode, no grant.
  IF p_mode IS NULL OR p_mode NOT IN ('test','live') THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'mode_required');
  END IF;
  IF v_o.mode IS DISTINCT FROM p_mode THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'mode_mismatch');
  END IF;
  IF p_mode <> 'live' AND NOT (v_o.tenant_id = ANY (COALESCE(p_test_tenants, '{}'::uuid[]))) THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'test_tenant_not_allowed');
  END IF;

  IF p_amount_paise IS DISTINCT FROM v_o.amount_paise THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'amount_mismatch');
  END IF;

  -- One payment, one grant, even across orders.
  IF EXISTS (SELECT 1 FROM public.billing_orders WHERE razorpay_payment_id = p_razorpay_payment_id) THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'payment_already_used');
  END IF;

  SELECT * INTO v_t FROM public.tenants WHERE id = v_o.tenant_id FOR UPDATE;
  SELECT period_months INTO v_months FROM public.billing_plan_prices WHERE plan = v_o.plan;
  v_months := COALESCE(v_months, 12);

  -- One year from the payment. Renewing the SAME plan before it lapses --
  -- while paid time is left OR during the 7 grace days after it ended --
  -- runs on from the old end date, so paying early never loses days and
  -- paying a few days late does not get them free. After grace, or for a
  -- different plan, the year starts now (20270174).
  v_start := now();
  IF upper(COALESCE(v_t.plan, '')) = v_o.plan AND v_t.plan_paid_until IS NOT NULL
     AND v_t.plan_paid_until + interval '7 days' > now() THEN
    v_start := v_t.plan_paid_until;
  END IF;
  v_end := v_start + make_interval(months => v_months);

  UPDATE public.billing_orders
     SET status = 'paid', razorpay_payment_id = p_razorpay_payment_id,
         paid_via = p_source, paid_at = now(),
         period_start = v_start, period_end = v_end, updated_at = now()
   WHERE id = v_o.id;

  -- A shop on its trial becomes ACTIVE: get_my_effective_plan drops a TRIAL
  -- shop to FREE when the trial ends, which must not happen to one that paid.
  UPDATE public.tenants
     SET plan = v_o.plan,
         plan_paid_until = v_end,
         status = CASE WHEN status = 'TRIAL' THEN 'ACTIVE' ELSE status END,
         updated_at = now()
   WHERE id = v_o.tenant_id;

  -- The older subscriptions row (admin portal, web billing banner) must not
  -- go on saying TRIAL/EXPIRED for a shop that has paid. Only an existing
  -- row is updated; none is created.
  UPDATE public.subscriptions
     SET plan = v_o.plan, status = 'ACTIVE', current_period_end = v_end, updated_at = now()
   WHERE tenant_id = v_o.tenant_id;

  RETURN jsonb_build_object('ok', true, 'tenant_id', v_o.tenant_id, 'plan', v_o.plan,
    'period_start', v_start, 'period_end', v_end);
END;
$$;

REVOKE ALL ON FUNCTION public.grant_paid_plan(text, text, integer, text, text, jsonb, text, uuid[]) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.grant_paid_plan(text, text, integer, text, text, jsonb, text, uuid[]) TO service_role;
