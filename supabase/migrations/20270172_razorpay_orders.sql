-- 20270172_razorpay_orders
-- ═══════════════════════════════════════════════════════════════════════════
-- Pay once for a year: Razorpay Standard Checkout through the Orders API.
--
-- Sits next to the subscription tables of 20260927_razorpay_billing (which it
-- reuses: billing_webhook_events for webhook idempotency). The money and
-- entitlement rules live here, in the database, not in the edge functions:
--
--   billing_plan_prices   what each plan costs, in paise. The edge function
--                         create-order reads the amount from here; the
--                         browser only ever names a plan.
--   billing_orders        one row per Razorpay order we created: tenant,
--                         plan, amount, order id, status, and once paid the
--                         payment id and the year it bought.
--   billing_order_terms() who may buy (the shop's OWNER) and for how much.
--   billing_record_order() stores the pending order.
--   billing_order_for_payment() an order only for the caller's own shop.
--   grant_paid_plan()     THE one path from a confirmed payment to
--                         tenants.plan. Idempotent on the payment id; the
--                         year runs from the payment, or from the current
--                         paid-until date when the shop already has paid
--                         time left on the same plan.
--
-- Every function is SECURITY DEFINER and revoked from every client role:
-- only the service role (inside create-order, verify-payment and the
-- signature-checked razorpay-webhook) can call them.
--
-- tenants.plan_paid_until is a new NULLABLE column with no default (shop
-- restore inserts every column from older backup files, which do not carry
-- it). No trigger is added on any shop table.
-- ═══════════════════════════════════════════════════════════════════════════

-- ── Prices ──────────────────────────────────────────────────────────────────
-- The ONE place a plan's price is set (paise a year). Change it with an
-- UPDATE, no deploy: create-order reads it on every call. PRO 299900 is the
-- founder price for the first 25 shops, planned to become 399900 later.
-- The display prices in src/lib/tenancy.js must say the same.
CREATE TABLE IF NOT EXISTS public.billing_plan_prices (
  plan          text PRIMARY KEY CHECK (plan IN ('GROWTH','PRO','ENTERPRISE')),
  amount_paise  integer NOT NULL CHECK (amount_paise >= 100),
  currency      text NOT NULL DEFAULT 'INR',
  period_months integer NOT NULL DEFAULT 12 CHECK (period_months > 0),
  updated_at    timestamptz NOT NULL DEFAULT now()
);

INSERT INTO public.billing_plan_prices (plan, amount_paise) VALUES
  ('GROWTH', 199900), ('PRO', 299900), ('ENTERPRISE', 799900)
ON CONFLICT (plan) DO NOTHING;

ALTER TABLE public.billing_plan_prices ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS billing_plan_prices_read ON public.billing_plan_prices;
CREATE POLICY billing_plan_prices_read ON public.billing_plan_prices FOR SELECT USING (true);

-- ── Orders ──────────────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS public.billing_orders (
  id                   uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id            uuid NOT NULL REFERENCES public.tenants(id) ON DELETE CASCADE,
  plan                 text NOT NULL CHECK (plan IN ('GROWTH','PRO','ENTERPRISE')),
  amount_paise         integer NOT NULL CHECK (amount_paise >= 100),
  currency             text NOT NULL DEFAULT 'INR',
  mode                 text NOT NULL DEFAULT 'test' CHECK (mode IN ('test','live')),
  razorpay_order_id    text NOT NULL UNIQUE,
  -- created -> paid. A failed attempt leaves it 'created' (the same order
  -- can still be paid from the checkout); nothing here is ever 'unpaid'.
  status               text NOT NULL DEFAULT 'created' CHECK (status IN ('created','paid')),
  razorpay_payment_id  text UNIQUE,
  paid_via             text,            -- 'verify' | 'webhook'
  paid_at              timestamptz,
  period_start         timestamptz,
  period_end           timestamptz,
  created_by           uuid,
  created_at           timestamptz NOT NULL DEFAULT now(),
  updated_at           timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS billing_orders_tenant_idx ON public.billing_orders(tenant_id, created_at DESC);

ALTER TABLE public.billing_orders ENABLE ROW LEVEL SECURITY;
-- The shop may READ its own orders (payment history). Nobody writes from a
-- client: no insert/update/delete policy.
DROP POLICY IF EXISTS billing_orders_read ON public.billing_orders;
CREATE POLICY billing_orders_read ON public.billing_orders
  FOR SELECT USING (tenant_id = public.current_tenant_id());

-- ── Paid time on the shop ───────────────────────────────────────────────────
ALTER TABLE public.tenants ADD COLUMN IF NOT EXISTS plan_paid_until timestamptz;
COMMENT ON COLUMN public.tenants.plan_paid_until IS
  'End of the year last paid for through billing_orders (20270172). NULL = never paid online.';

-- ── Who may buy, and for how much ───────────────────────────────────────────
-- The OWNER of the shop: tenants.owner_id, or a user of that shop whose roles
-- include OWNER. Raises with a HINT the edge function maps to a status code.
CREATE OR REPLACE FUNCTION public.billing_order_terms(p_user_id uuid, p_plan text)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_tenant uuid;
  v_roles  text[];
  v_owner  uuid;
  v_price  public.billing_plan_prices%ROWTYPE;
BEGIN
  SELECT * INTO v_price FROM public.billing_plan_prices WHERE plan = upper(btrim(COALESCE(p_plan, '')));
  IF NOT FOUND THEN
    RAISE EXCEPTION USING MESSAGE = 'That is not a plan that can be bought.', HINT = 'BAD_PLAN';
  END IF;

  SELECT u.tenant_id, u.roles INTO v_tenant, v_roles
    FROM public.users u
   WHERE u.id = p_user_id::text AND u.deleted_at IS NULL;
  IF v_tenant IS NULL THEN
    RAISE EXCEPTION USING MESSAGE = 'No shop for this sign-in.', HINT = 'NOT_OWNER';
  END IF;
  SELECT t.owner_id INTO v_owner FROM public.tenants t WHERE t.id = v_tenant;
  IF NOT (v_owner::text = p_user_id::text OR 'OWNER' = ANY(COALESCE(v_roles, '{}'))) THEN
    RAISE EXCEPTION USING MESSAGE = 'Only the shop owner can buy a plan.', HINT = 'NOT_OWNER';
  END IF;

  RETURN jsonb_build_object(
    'tenant_id', v_tenant, 'plan', v_price.plan,
    'amount_paise', v_price.amount_paise, 'currency', v_price.currency);
END;
$$;

-- ── Store the pending order ─────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public.billing_record_order(
  p_user_id uuid, p_plan text, p_razorpay_order_id text, p_amount_paise integer,
  p_currency text, p_mode text)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_terms jsonb := public.billing_order_terms(p_user_id, p_plan);
  v_id uuid;
BEGIN
  -- The order Razorpay made must be for the price we asked for.
  IF p_amount_paise IS DISTINCT FROM (v_terms->>'amount_paise')::int THEN
    RAISE EXCEPTION USING MESSAGE = 'Order amount does not match the plan price.', HINT = 'AMOUNT_MISMATCH';
  END IF;
  INSERT INTO public.billing_orders (tenant_id, plan, amount_paise, currency, mode, razorpay_order_id, created_by)
  VALUES ((v_terms->>'tenant_id')::uuid, v_terms->>'plan', p_amount_paise,
          COALESCE(p_currency, 'INR'), COALESCE(p_mode, 'test'), p_razorpay_order_id, p_user_id)
  RETURNING id INTO v_id;
  RETURN v_id;
END;
$$;

-- ── An order, only for the caller's own shop ───────────────────────────────
CREATE OR REPLACE FUNCTION public.billing_order_for_payment(p_user_id uuid, p_razorpay_order_id text)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_tenant uuid;
  v_o public.billing_orders%ROWTYPE;
BEGIN
  SELECT u.tenant_id INTO v_tenant FROM public.users u
   WHERE u.id = p_user_id::text AND u.deleted_at IS NULL;
  SELECT * INTO v_o FROM public.billing_orders WHERE razorpay_order_id = p_razorpay_order_id;
  IF NOT FOUND OR v_tenant IS NULL OR v_o.tenant_id <> v_tenant THEN
    RAISE EXCEPTION USING MESSAGE = 'No such order for this shop.', HINT = 'NOT_YOUR_ORDER';
  END IF;
  RETURN jsonb_build_object('tenant_id', v_o.tenant_id, 'plan', v_o.plan,
    'amount_paise', v_o.amount_paise, 'currency', v_o.currency, 'status', v_o.status,
    'razorpay_payment_id', v_o.razorpay_payment_id, 'period_end', v_o.period_end);
END;
$$;

-- ── THE grant ───────────────────────────────────────────────────────────────
-- Called by verify-payment (after the signature AND Razorpay's own record of
-- the payment were checked) and by the webhook (signature-checked). Whichever
-- arrives first grants; the other is a no-op.
CREATE OR REPLACE FUNCTION public.grant_paid_plan(
  p_razorpay_order_id   text,
  p_razorpay_payment_id text,
  p_amount_paise        integer,
  p_source              text,
  p_event_id            text DEFAULT NULL,
  p_payload             jsonb DEFAULT '{}'::jsonb)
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

  -- One year from the payment; extended from the current end when the shop
  -- already has paid time left on this same plan.
  v_start := now();
  IF upper(COALESCE(v_t.plan, '')) = v_o.plan AND v_t.plan_paid_until IS NOT NULL
     AND v_t.plan_paid_until > now() THEN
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

  RETURN jsonb_build_object('ok', true, 'tenant_id', v_o.tenant_id, 'plan', v_o.plan,
    'period_start', v_start, 'period_end', v_end);
END;
$$;

REVOKE ALL ON FUNCTION public.billing_order_terms(uuid, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.billing_record_order(uuid, text, text, integer, text, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.billing_order_for_payment(uuid, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.grant_paid_plan(text, text, integer, text, text, jsonb) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.billing_order_terms(uuid, text) TO service_role;
GRANT EXECUTE ON FUNCTION public.billing_record_order(uuid, text, text, integer, text, text) TO service_role;
GRANT EXECUTE ON FUNCTION public.billing_order_for_payment(uuid, text) TO service_role;
GRANT EXECUTE ON FUNCTION public.grant_paid_plan(text, text, integer, text, text, jsonb) TO service_role;

COMMENT ON FUNCTION public.grant_paid_plan IS
  'The only path from a confirmed one-year Razorpay payment to tenants.plan (20270172). Service role only.';
