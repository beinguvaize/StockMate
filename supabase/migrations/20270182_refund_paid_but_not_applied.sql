-- 20270182_refund_paid_but_not_applied
-- ═══════════════════════════════════════════════════════════════════════════
-- A payment Razorpay CAPTURED that bought nothing is refunded in full,
-- automatically. Until now grant_paid_plan() refused such a payment and a
-- person had to refund it by hand.
--
-- Typical case: the Upgrade dialog open in two tabs (or web + another device),
-- both paid. The first grants; the second was priced on a state that no longer
-- exists (order_stale). Prevention is in the web and in create-order (which
-- re-prices), and a grant now marks the shop's other unpaid orders SUPERSEDED,
-- but a Razorpay sheet that is already open can still be paid.
--
-- "Paid but not applied" reasons that are refunded automatically (the money
-- arrived for one of our orders, signature-checked, and granted nothing):
--   order_stale        the shop's plan / paid-until moved since the quote
--   order_superseded   another order for this shop was granted first (new)
--   period_ended       an upgrade for a period that has since ended
--   order_already_paid a DIFFERENT payment for an order already paid
--   order_refunded     a DIFFERENT payment for an order already refunded
--   amount_mismatch    the captured amount is not the order's amount
-- Deliberately NOT refunded automatically (logged, a person decides):
--   payment_already_used    this payment already granted another order:
--                           refunding it would undo a plan that IS applied
--   mode_required / mode_mismatch / test_tenant_not_allowed
--                           configuration problems: the keys in use may not
--                           even be the account that took the payment
--   unknown_order           not one of our orders (other products on the
--                           same Razorpay account): never ours to refund
--
-- Who does what:
--   grant_paid_plan()        decides, and records the refund INTENT in
--                            billing_refunds in the same transaction (one row
--                            per payment id: UNIQUE, so never twice).
--   billing_refund_claim()   hands the edge function a due refund to call
--                            Razorpay for (a lease: one caller at a time).
--   billing_refund_record()  stores what Razorpay answered (refund id, or the
--                            real error; failures back off and stay due).
--   billing_refund_failed()  refund.failed webhook: due again, new key.
--   revert_paid_plan()       refund.processed for such a payment marks the row
--                            processed and NEVER touches the shop's plan.
--   billing_refunds_due()    the retry sweep (billing-refund-retry function,
--                            pg_cron every 10 minutes through pg_net).
-- The edge functions only make the HTTP calls.
--
-- Idempotency at Razorpay: X-Refund-Idempotency header = idempotency_key
-- (stable per payment; a new generation only after Razorpay itself failed the
-- refund). The edge function also reads the payment first and records an
-- existing refund instead of asking for another.
--
-- Visibility: billing_refunds_attention (service_role only) lists every
-- refund that needs a person or is overdue. The shop's owner can read the
-- shop's own billing_refunds rows (the web says "being refunded").
--
-- Backups: billing_refunds has tenant_id, so it is added to
-- shop_backup_excluded() like the other billing tables.
-- Signatures: grant_paid_plan and revert_paid_plan keep theirs (CREATE OR
-- REPLACE, volatile, SECURITY DEFINER as before). No column added to an
-- existing table. billing_orders.status gains 'superseded'.
-- ═══════════════════════════════════════════════════════════════════════════

-- ── The refund record ──────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS public.billing_refunds (
  id                     bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  razorpay_payment_id    text NOT NULL UNIQUE,
  razorpay_order_id      text,
  tenant_id              uuid REFERENCES public.tenants(id) ON DELETE SET NULL,
  mode                   text NOT NULL CHECK (mode IN ('test','live')),
  amount_paise           integer NOT NULL CHECK (amount_paise > 0),
  reason                 text NOT NULL,
  -- pending     intent recorded, Razorpay not asked yet
  -- processing  an edge function holds the lease and is calling Razorpay
  -- failed      the last call failed (last_error); due again at next_attempt_at
  -- requested   Razorpay accepted the refund (razorpay_refund_id)
  -- processed   refund.processed arrived: the money has gone back
  -- manual      gave up after 20 attempts: a person must act
  status                 text NOT NULL DEFAULT 'pending'
                         CHECK (status IN ('pending','processing','failed','requested','processed','manual')),
  key_generation         integer NOT NULL DEFAULT 1,
  attempts               integer NOT NULL DEFAULT 0,
  last_error             text,
  claimed_at             timestamptz,
  next_attempt_at        timestamptz NOT NULL DEFAULT now(),
  razorpay_refund_id     text,
  razorpay_refund_status text,
  requested_at           timestamptz,
  processed_at           timestamptz,
  created_at             timestamptz NOT NULL DEFAULT now(),
  updated_at             timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS billing_refunds_tenant_idx ON public.billing_refunds(tenant_id, created_at DESC);
CREATE INDEX IF NOT EXISTS billing_refunds_due_idx ON public.billing_refunds(next_attempt_at)
  WHERE status IN ('pending','processing','failed');
ALTER TABLE public.billing_refunds ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS billing_refunds_read ON public.billing_refunds;
CREATE POLICY billing_refunds_read ON public.billing_refunds
  FOR SELECT USING (tenant_id = public.current_tenant_id());
REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON public.billing_refunds FROM anon, authenticated;
REVOKE ALL ON public.billing_refunds FROM anon;
COMMENT ON TABLE public.billing_refunds IS
  'Automatic full refunds of captured payments that granted nothing (20270182). One row per payment.';

-- ── Orders: superseded ─────────────────────────────────────────────────────
DO $c$
BEGIN
  ALTER TABLE public.billing_orders DROP CONSTRAINT IF EXISTS billing_orders_status_check;
  ALTER TABLE public.billing_orders ADD CONSTRAINT billing_orders_status_check
    CHECK (status IN ('created','paid','refunded','superseded'));
END $c$;

-- ── Keep billing_refunds out of shop backups (anchored on the live body) ───
DO $p$
DECLARE
  v_src text;
  v_old text := E'\n  ]::text[]';
BEGIN
  SELECT prosrc INTO v_src FROM pg_proc
   WHERE proname = 'shop_backup_excluded' AND pronamespace = 'public'::regnamespace;
  IF v_src IS NULL OR (length(v_src) - length(replace(v_src, v_old, ''))) / length(v_old) <> 1 THEN
    RAISE EXCEPTION 'anchor not found exactly once in shop_backup_excluded';
  END IF;
  IF position('''billing_refunds''' in v_src) = 0 THEN
    EXECUTE format($f$CREATE OR REPLACE FUNCTION public.shop_backup_excluded()
RETURNS text[] LANGUAGE sql IMMUTABLE AS %L$f$, replace(v_src, v_old, ', ''billing_refunds''' || v_old));
  END IF;
END $p$;

DO $chk$
BEGIN
  IF EXISTS (SELECT 1 FROM public.shop_backup_tables()
              WHERE table_name IN ('billing_orders','billing_plan_events','billing_refunds')) THEN
    RAISE EXCEPTION 'billing tables must not be part of a shop backup';
  END IF;
END $chk$;

-- ── Small helpers ──────────────────────────────────────────────────────────
-- Lease: a 'processing' row older than this is treated as abandoned (the
-- function died mid-call). Safe to retry: the idempotency key and the
-- payment read-back stop a second refund.
CREATE OR REPLACE FUNCTION public._billing_refund_lease()
RETURNS interval LANGUAGE sql IMMUTABLE AS $$ SELECT interval '5 minutes' $$;

-- Is a refund row in a state where Razorpay should be asked (now)?
CREATE OR REPLACE FUNCTION public._billing_refund_is_due(r public.billing_refunds, p_now timestamptz DEFAULT now())
RETURNS boolean LANGUAGE sql STABLE AS $$
  SELECT r.status = 'pending'
      OR (r.status = 'failed' AND r.next_attempt_at <= p_now)
      OR (r.status = 'processing' AND (r.claimed_at IS NULL OR r.claimed_at <= p_now - public._billing_refund_lease()))
$$;

CREATE OR REPLACE FUNCTION public._billing_refund_due_for(p_payment_id text)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT COALESCE((SELECT public._billing_refund_is_due(r) FROM public.billing_refunds r
                    WHERE r.razorpay_payment_id = p_payment_id), false)
$$;

-- Record the intent (once per payment) and build grant_paid_plan's answer.
-- The answer carries the shop's CURRENT plan so the web can show it.
CREATE OR REPLACE FUNCTION public._billing_not_applied(
  p_o public.billing_orders, p_payment_id text, p_amount_paise integer, p_reason text)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
  v_amt integer := COALESCE(p_amount_paise, p_o.amount_paise);
  v_t   public.tenants%ROWTYPE;
BEGIN
  IF v_amt IS NOT NULL AND v_amt > 0 THEN
    INSERT INTO public.billing_refunds (razorpay_payment_id, razorpay_order_id, tenant_id, mode, amount_paise, reason)
    VALUES (p_payment_id, p_o.razorpay_order_id, p_o.tenant_id, COALESCE(p_o.mode, 'test'), v_amt, p_reason)
    ON CONFLICT (razorpay_payment_id) DO NOTHING;
  END IF;
  SELECT * INTO v_t FROM public.tenants WHERE id = p_o.tenant_id;
  RETURN jsonb_build_object('ok', false, 'reason', p_reason, 'not_applied', true,
    'refund_due', public._billing_refund_due_for(p_payment_id),
    'tenant_id', p_o.tenant_id,
    'current_plan', upper(COALESCE(v_t.plan, 'FREE')), 'plan_paid_until', v_t.plan_paid_until);
END;
$$;

-- ── THE grant (same signature; adds the refund intent and supersede) ───────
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
  v_r      public.billing_refunds%ROWTYPE;
  v_start  timestamptz;
  v_end    timestamptz;
  v_months integer;
  v_value  integer;
BEGIN
  IF p_razorpay_order_id IS NULL OR p_razorpay_payment_id IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'missing_ids');
  END IF;

  -- Webhook retries: Razorpay's event id. A retry still reports a refund
  -- that is due, so a failed refund call is tried again on redelivery.
  IF p_event_id IS NOT NULL THEN
    INSERT INTO public.billing_webhook_events (event_id, event_type, payload)
    VALUES (p_event_id, 'order:' || COALESCE(p_source, ''), p_payload)
    ON CONFLICT (event_id) DO NOTHING;
    IF NOT FOUND THEN
      RETURN jsonb_build_object('ok', true, 'duplicate', true,
        'refund_due', public._billing_refund_due_for(p_razorpay_payment_id));
    END IF;
  END IF;

  SELECT * INTO v_o FROM public.billing_orders
   WHERE razorpay_order_id = p_razorpay_order_id
   FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'unknown_order');
  END IF;

  -- A payment already being refunded never grants, even if the shop has
  -- since gone back to the state the order was priced on.
  SELECT * INTO v_r FROM public.billing_refunds WHERE razorpay_payment_id = p_razorpay_payment_id;
  IF FOUND THEN
    RETURN public._billing_not_applied(v_o, p_razorpay_payment_id, p_amount_paise, v_r.reason);
  END IF;

  IF v_o.status = 'refunded' THEN
    IF v_o.razorpay_payment_id IS DISTINCT FROM p_razorpay_payment_id THEN
      RETURN public._billing_not_applied(v_o, p_razorpay_payment_id, p_amount_paise, 'order_refunded');
    END IF;
    RETURN jsonb_build_object('ok', false, 'reason', 'order_refunded', 'tenant_id', v_o.tenant_id);
  END IF;
  IF v_o.status = 'paid' THEN
    -- The same payment again (verify after webhook, or the reverse): done.
    IF v_o.razorpay_payment_id = p_razorpay_payment_id THEN
      RETURN jsonb_build_object('ok', true, 'duplicate', true,
        'tenant_id', v_o.tenant_id, 'plan', v_o.plan, 'period_end', v_o.period_end);
    END IF;
    -- A different payment for an order already paid: refunded in full.
    RETURN public._billing_not_applied(v_o, p_razorpay_payment_id, p_amount_paise, 'order_already_paid');
  END IF;

  -- Test mode may only ever grant a listed shop, and a test order is never
  -- granted by live keys (or the reverse). Fail closed: no mode, no grant.
  -- Not refunded automatically: the keys in use may not match the payment.
  IF p_mode IS NULL OR p_mode NOT IN ('test','live') THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'mode_required');
  END IF;
  IF v_o.mode IS DISTINCT FROM p_mode THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'mode_mismatch');
  END IF;
  IF p_mode <> 'live' AND NOT (v_o.tenant_id = ANY (COALESCE(p_test_tenants, '{}'::uuid[]))) THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'test_tenant_not_allowed');
  END IF;

  -- One payment, one grant, even across orders. Never refunded here: that
  -- payment DID buy something.
  IF EXISTS (SELECT 1 FROM public.billing_orders WHERE razorpay_payment_id = p_razorpay_payment_id) THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'payment_already_used');
  END IF;

  IF p_amount_paise IS DISTINCT FROM v_o.amount_paise THEN
    RETURN public._billing_not_applied(v_o, p_razorpay_payment_id, p_amount_paise, 'amount_mismatch');
  END IF;

  IF v_o.status = 'superseded' THEN
    RETURN public._billing_not_applied(v_o, p_razorpay_payment_id, p_amount_paise, 'order_superseded');
  END IF;

  SELECT * INTO v_t FROM public.tenants WHERE id = v_o.tenant_id FOR UPDATE;
  SELECT period_months INTO v_months FROM public.billing_plan_prices WHERE plan = v_o.plan;
  v_months := COALESCE(v_months, 12);
  v_value := v_o.amount_paise;

  IF v_o.kind IS NULL THEN
    -- An order made before 20270181: the rule it was sold under.
    v_start := now();
    IF upper(COALESCE(v_t.plan, '')) = v_o.plan AND v_t.plan_paid_until IS NOT NULL
       AND v_t.plan_paid_until > now() THEN
      v_start := v_t.plan_paid_until;
    END IF;
    v_end := v_start + make_interval(months => v_months);
  ELSE
    -- The order buys exactly what it was priced for. If the shop's plan or
    -- paid-until moved since, it is not granted and is refunded in full.
    IF upper(COALESCE(v_t.plan, 'FREE')) IS DISTINCT FROM v_o.from_plan
       OR v_t.plan_paid_until IS DISTINCT FROM v_o.from_paid_until THEN
      RETURN public._billing_not_applied(v_o, p_razorpay_payment_id, p_amount_paise, 'order_stale');
    END IF;
    IF v_o.kind = 'new' THEN
      v_start := now();
      v_end := v_start + make_interval(months => v_months);
    ELSIF v_o.kind = 'renew' THEN
      v_start := greatest(v_o.from_paid_until, now());
      v_end := v_start + make_interval(months => v_months);
    ELSE -- upgrade: the paid-until does not move
      IF v_o.from_paid_until IS NULL OR v_o.from_paid_until <= now() THEN
        RETURN public._billing_not_applied(v_o, p_razorpay_payment_id, p_amount_paise, 'period_ended');
      END IF;
      v_start := now();
      v_end := v_o.from_paid_until;
      v_value := (v_o.quote->>'list_price_paise')::int;
    END IF;
  END IF;

  UPDATE public.billing_orders
     SET status = 'paid', razorpay_payment_id = p_razorpay_payment_id,
         paid_via = p_source, paid_at = now(),
         period_start = v_start, period_end = v_end,
         plan_value_paise = v_value,
         prev_plan = v_t.plan, prev_paid_until = v_t.plan_paid_until,
         prev_status = v_t.status, prev_plan_after = v_t.plan_after_period,
         updated_at = now()
   WHERE id = v_o.id;

  -- Every other unpaid order of this shop was priced on the state that just
  -- changed: a late payment for one of them gets a clear answer (and a refund).
  -- Pre-20270181 orders (kind NULL) keep their own rule.
  UPDATE public.billing_orders
     SET status = 'superseded', updated_at = now()
   WHERE tenant_id = v_o.tenant_id AND status = 'created' AND kind IS NOT NULL AND id <> v_o.id;

  UPDATE public.tenants
     SET plan = v_o.plan,
         plan_paid_until = v_end,
         plan_after_period = NULL,
         status = CASE WHEN status = 'TRIAL' THEN 'ACTIVE' ELSE status END,
         updated_at = now()
   WHERE id = v_o.tenant_id;

  INSERT INTO public.billing_plan_events (tenant_id, kind, from_plan, to_plan, detail)
  VALUES (v_o.tenant_id, 'grant', v_t.plan, v_o.plan, jsonb_build_object(
    'order', v_o.razorpay_order_id, 'order_kind', v_o.kind, 'amount_paise', v_o.amount_paise,
    'paid_until_before', v_t.plan_paid_until, 'paid_until_after', v_end));

  RETURN jsonb_build_object('ok', true, 'tenant_id', v_o.tenant_id, 'plan', v_o.plan,
    'kind', v_o.kind, 'period_start', v_start, 'period_end', v_end);
END;
$$;

-- ── Refund: same signature; an unapplied payment never reverts a plan ──────
CREATE OR REPLACE FUNCTION public.revert_paid_plan(
  p_razorpay_payment_id text,
  p_refunded_paise      integer,
  p_refund_id           text DEFAULT NULL,
  p_event_id            text DEFAULT NULL,
  p_payload             jsonb DEFAULT '{}'::jsonb,
  p_mode                text DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_o public.billing_orders%ROWTYPE;
  v_t public.tenants%ROWTYPE;
  v_r public.billing_refunds%ROWTYPE;
BEGIN
  IF p_razorpay_payment_id IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'missing_ids');
  END IF;
  IF p_event_id IS NOT NULL THEN
    INSERT INTO public.billing_webhook_events (event_id, event_type, payload)
    VALUES (p_event_id, 'refund:webhook', p_payload)
    ON CONFLICT (event_id) DO NOTHING;
    IF NOT FOUND THEN
      RETURN jsonb_build_object('ok', true, 'duplicate', true);
    END IF;
  END IF;

  -- A payment that granted nothing (auto-refunded, or refunded by hand while
  -- its intent was recorded): mark the refund done, leave the shop alone.
  SELECT * INTO v_r FROM public.billing_refunds
   WHERE razorpay_payment_id = p_razorpay_payment_id FOR UPDATE;
  IF FOUND THEN
    IF p_mode IS NULL OR v_r.mode IS DISTINCT FROM p_mode THEN
      RETURN jsonb_build_object('ok', false, 'reason', 'mode_mismatch');
    END IF;
    IF p_refunded_paise IS NULL OR p_refunded_paise < v_r.amount_paise THEN
      RETURN jsonb_build_object('ok', true, 'partial', true, 'unapplied', true, 'tenant_id', v_r.tenant_id,
        'refunded_paise', p_refunded_paise, 'amount_paise', v_r.amount_paise);
    END IF;
    UPDATE public.billing_refunds
       SET status = 'processed', processed_at = COALESCE(processed_at, now()),
           razorpay_refund_id = COALESCE(p_refund_id, razorpay_refund_id),
           razorpay_refund_status = 'processed', claimed_at = NULL, last_error = NULL,
           updated_at = now()
     WHERE id = v_r.id;
    RETURN jsonb_build_object('ok', true, 'reverted', false, 'unapplied', true,
      'reason', 'unapplied_payment_refunded', 'tenant_id', v_r.tenant_id);
  END IF;

  SELECT * INTO v_o FROM public.billing_orders
   WHERE razorpay_payment_id = p_razorpay_payment_id FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'unknown_order');
  END IF;
  IF p_mode IS NULL OR v_o.mode IS DISTINCT FROM p_mode THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'mode_mismatch');
  END IF;
  IF v_o.status = 'refunded' THEN
    RETURN jsonb_build_object('ok', true, 'duplicate', true, 'tenant_id', v_o.tenant_id);
  END IF;
  IF v_o.status <> 'paid' THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'not_paid');
  END IF;
  IF p_refunded_paise IS NULL OR p_refunded_paise < v_o.amount_paise THEN
    RETURN jsonb_build_object('ok', true, 'partial', true, 'tenant_id', v_o.tenant_id,
      'refunded_paise', p_refunded_paise, 'amount_paise', v_o.amount_paise);
  END IF;

  UPDATE public.billing_orders
     SET status = 'refunded', refunded_at = now(), refunded_paise = p_refunded_paise,
         refund_id = p_refund_id, updated_at = now()
   WHERE id = v_o.id;

  IF v_o.kind IS NULL THEN
    RETURN jsonb_build_object('ok', true, 'reverted', false, 'reason', 'no_prior_state', 'tenant_id', v_o.tenant_id);
  END IF;

  SELECT * INTO v_t FROM public.tenants WHERE id = v_o.tenant_id FOR UPDATE;
  IF EXISTS (SELECT 1 FROM public.billing_orders
              WHERE tenant_id = v_o.tenant_id AND status = 'paid' AND id <> v_o.id
                AND paid_at > v_o.paid_at) THEN
    RETURN jsonb_build_object('ok', true, 'reverted', false, 'reason', 'later_orders_exist', 'tenant_id', v_o.tenant_id);
  END IF;
  IF upper(COALESCE(v_t.plan, 'FREE')) IS DISTINCT FROM v_o.plan
     OR v_t.plan_paid_until IS DISTINCT FROM v_o.period_end THEN
    RETURN jsonb_build_object('ok', true, 'reverted', false, 'reason', 'shop_changed_since', 'tenant_id', v_o.tenant_id);
  END IF;

  UPDATE public.tenants
     SET plan = v_o.prev_plan,
         plan_paid_until = v_o.prev_paid_until,
         status = COALESCE(v_o.prev_status, status),
         plan_after_period = v_o.prev_plan_after,
         updated_at = now()
   WHERE id = v_o.tenant_id;

  INSERT INTO public.billing_plan_events (tenant_id, kind, from_plan, to_plan, detail)
  VALUES (v_o.tenant_id, 'refund', v_t.plan, v_o.prev_plan, jsonb_build_object(
    'order', v_o.razorpay_order_id, 'refund', p_refund_id, 'refunded_paise', p_refunded_paise,
    'paid_until_before', v_t.plan_paid_until, 'paid_until_after', v_o.prev_paid_until));

  RETURN jsonb_build_object('ok', true, 'reverted', true, 'tenant_id', v_o.tenant_id,
    'plan', v_o.prev_plan, 'plan_paid_until', v_o.prev_paid_until);
END;
$$;

-- ── Claim a due refund (lease) ─────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public.billing_refund_claim(p_payment_id text, p_mode text)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
  r public.billing_refunds%ROWTYPE;
BEGIN
  SELECT * INTO r FROM public.billing_refunds WHERE razorpay_payment_id = p_payment_id FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('claimed', false, 'reason', 'no_refund');
  END IF;
  IF p_mode IS NULL OR r.mode IS DISTINCT FROM p_mode THEN
    -- The keys in use are not the ones that took this payment.
    RETURN jsonb_build_object('claimed', false, 'reason', 'mode_mismatch', 'status', r.status);
  END IF;
  IF NOT public._billing_refund_is_due(r) THEN
    RETURN jsonb_build_object('claimed', false, 'reason',
      CASE WHEN r.status = 'processing' THEN 'in_progress'
           WHEN r.status = 'failed' THEN 'not_due' ELSE 'done' END,
      'status', r.status, 'next_attempt_at', r.next_attempt_at, 'razorpay_refund_id', r.razorpay_refund_id);
  END IF;
  UPDATE public.billing_refunds
     SET status = 'processing', claimed_at = now(), attempts = attempts + 1, updated_at = now()
   WHERE id = r.id;
  RETURN jsonb_build_object('claimed', true, 'payment_id', r.razorpay_payment_id,
    'order_id', r.razorpay_order_id, 'amount_paise', r.amount_paise, 'reason', r.reason,
    'attempt', r.attempts + 1,
    'idempotency_key', 'blrf_' || regexp_replace(r.razorpay_payment_id, '[^A-Za-z0-9_-]', '', 'g') || '_g' || r.key_generation);
END;
$$;

-- ── Store Razorpay's answer ────────────────────────────────────────────────
-- p_ok true: Razorpay accepted (or had already made) the refund.
-- p_ok false: p_error is the real reason; the row backs off and stays due
-- (1, 2, 4 ... minutes, at most 6 hours), 'manual' after 20 attempts.
CREATE OR REPLACE FUNCTION public.billing_refund_record(
  p_payment_id text, p_ok boolean, p_refund_id text DEFAULT NULL,
  p_refund_status text DEFAULT NULL, p_error text DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
  r public.billing_refunds%ROWTYPE;
BEGIN
  SELECT * INTO r FROM public.billing_refunds WHERE razorpay_payment_id = p_payment_id FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'no_refund');
  END IF;
  IF r.status = 'processed' THEN
    RETURN jsonb_build_object('ok', true, 'status', 'processed');
  END IF;
  IF p_ok THEN
    UPDATE public.billing_refunds
       SET status = CASE WHEN p_refund_status = 'processed' THEN 'processed' ELSE 'requested' END,
           razorpay_refund_id = COALESCE(p_refund_id, razorpay_refund_id),
           razorpay_refund_status = COALESCE(p_refund_status, razorpay_refund_status),
           requested_at = COALESCE(requested_at, now()),
           processed_at = CASE WHEN p_refund_status = 'processed' THEN COALESCE(processed_at, now()) ELSE processed_at END,
           claimed_at = NULL, last_error = NULL, updated_at = now()
     WHERE id = r.id
    RETURNING * INTO r;
  ELSE
    -- Never overwrite a refund Razorpay already accepted with a later failure
    -- of a duplicate call.
    IF r.status = 'requested' THEN
      RETURN jsonb_build_object('ok', true, 'status', r.status, 'ignored', true);
    END IF;
    UPDATE public.billing_refunds
       SET status = CASE WHEN r.attempts >= 20 THEN 'manual' ELSE 'failed' END,
           last_error = left(COALESCE(NULLIF(p_error, ''), 'unknown error'), 1000),
           next_attempt_at = now() + least(interval '6 hours', make_interval(mins => power(2, least(r.attempts, 9))::int)),
           claimed_at = NULL, updated_at = now()
     WHERE id = r.id
    RETURNING * INTO r;
  END IF;
  RETURN jsonb_build_object('ok', true, 'status', r.status, 'next_attempt_at', r.next_attempt_at,
    'razorpay_refund_id', r.razorpay_refund_id);
END;
$$;

-- ── refund.failed from Razorpay: due again, with a new idempotency key ─────
CREATE OR REPLACE FUNCTION public.billing_refund_failed(
  p_payment_id text, p_refund_id text, p_error text, p_mode text)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
  r public.billing_refunds%ROWTYPE;
BEGIN
  SELECT * INTO r FROM public.billing_refunds WHERE razorpay_payment_id = p_payment_id FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', true, 'ignored', true, 'reason', 'no_refund');
  END IF;
  IF p_mode IS NULL OR r.mode IS DISTINCT FROM p_mode THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'mode_mismatch');
  END IF;
  -- Only the refund we asked for, and only while not yet done.
  IF r.status = 'processed' OR (r.razorpay_refund_id IS NOT NULL AND p_refund_id IS DISTINCT FROM r.razorpay_refund_id) THEN
    RETURN jsonb_build_object('ok', true, 'ignored', true, 'status', r.status);
  END IF;
  UPDATE public.billing_refunds
     SET status = CASE WHEN attempts >= 20 THEN 'manual' ELSE 'failed' END,
         key_generation = key_generation + 1,
         razorpay_refund_status = 'failed',
         razorpay_refund_id = NULL,
         last_error = left('Razorpay failed the refund ' || COALESCE(p_refund_id, '') || ': ' || COALESCE(NULLIF(p_error, ''), 'no reason given'), 1000),
         next_attempt_at = now() + interval '10 minutes',
         claimed_at = NULL, updated_at = now()
   WHERE id = r.id
  RETURNING * INTO r;
  RETURN jsonb_build_object('ok', true, 'status', r.status);
END;
$$;

-- ── The retry sweep's list ─────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public.billing_refunds_due(p_mode text, p_limit integer DEFAULT 10)
RETURNS SETOF text
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
AS $$
  SELECT r.razorpay_payment_id FROM public.billing_refunds r
   WHERE r.mode = p_mode AND public._billing_refund_is_due(r)
   ORDER BY r.next_attempt_at, r.id
   LIMIT greatest(1, least(COALESCE(p_limit, 10), 50))
$$;

-- ── What needs a person (admin: SQL editor, service_role) ──────────────────
CREATE OR REPLACE VIEW public.billing_refunds_attention
WITH (security_invoker = true) AS
SELECT r.*,
       CASE
         WHEN r.status = 'manual' THEN 'gave up after repeated failures: refund by hand in Razorpay'
         WHEN r.status = 'failed' THEN 'last attempt failed; retrying automatically'
         WHEN r.status = 'processing' AND r.claimed_at <= now() - public._billing_refund_lease() THEN 'call abandoned; will be retried'
         WHEN r.status = 'pending' AND r.created_at <= now() - interval '30 minutes' THEN 'not yet sent to Razorpay'
         WHEN r.status = 'requested' AND r.requested_at <= now() - interval '10 days' THEN 'Razorpay accepted it but has not confirmed it done'
       END AS attention
  FROM public.billing_refunds r
 WHERE r.status IN ('manual','failed')
    OR (r.status = 'processing' AND r.claimed_at <= now() - public._billing_refund_lease())
    OR (r.status = 'pending' AND r.created_at <= now() - interval '30 minutes')
    OR (r.status = 'requested' AND r.requested_at <= now() - interval '10 days');
REVOKE ALL ON public.billing_refunds_attention FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.billing_refunds_attention TO service_role;

-- ── Cron key for the retry sweep (vault, same pattern as drive-backup) ─────
--   select vault.create_secret(encode(gen_random_bytes(32), 'hex'), 'billing_cron_secret');
--   select vault.create_secret('https://<project-ref>.supabase.co/functions/v1/billing-refund-retry', 'billing_refund_retry_url');
CREATE OR REPLACE FUNCTION public.billing_cron_secret_ok(p_secret text)
RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public'
AS $$
  SELECT p_secret IS NOT NULL AND length(p_secret) >= 32 AND EXISTS (
    SELECT 1 FROM vault.decrypted_secrets
     WHERE name = 'billing_cron_secret' AND decrypted_secret = p_secret);
$$;

-- ── Who may call what ──────────────────────────────────────────────────────
REVOKE ALL ON FUNCTION public._billing_refund_is_due(public.billing_refunds, timestamptz) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public._billing_refund_due_for(text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public._billing_not_applied(public.billing_orders, text, integer, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.billing_refund_claim(text, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.billing_refund_record(text, boolean, text, text, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.billing_refund_failed(text, text, text, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.billing_refunds_due(text, integer) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.billing_cron_secret_ok(text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.grant_paid_plan(text, text, integer, text, text, jsonb, text, uuid[]) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.revert_paid_plan(text, integer, text, text, jsonb, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._billing_refund_is_due(public.billing_refunds, timestamptz) TO service_role;
GRANT EXECUTE ON FUNCTION public._billing_refund_due_for(text) TO service_role;
GRANT EXECUTE ON FUNCTION public._billing_not_applied(public.billing_orders, text, integer, text) TO service_role;
GRANT EXECUTE ON FUNCTION public.billing_refund_claim(text, text) TO service_role;
GRANT EXECUTE ON FUNCTION public.billing_refund_record(text, boolean, text, text, text) TO service_role;
GRANT EXECUTE ON FUNCTION public.billing_refund_failed(text, text, text, text) TO service_role;
GRANT EXECUTE ON FUNCTION public.billing_refunds_due(text, integer) TO service_role;
GRANT EXECUTE ON FUNCTION public.billing_cron_secret_ok(text) TO service_role;
GRANT EXECUTE ON FUNCTION public.grant_paid_plan(text, text, integer, text, text, jsonb, text, uuid[]) TO service_role;
GRANT EXECUTE ON FUNCTION public.revert_paid_plan(text, integer, text, text, jsonb, text) TO service_role;

-- ── The retry job: every 10 minutes, and only when something is due ───────
-- Fires only if the vault holds the URL (so DEV never calls PROD) and a
-- refund is due; the function checks the cron key against the vault.
DO $cron$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_cron')
     AND EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_net') THEN
    PERFORM cron.unschedule(jobid) FROM cron.job WHERE jobname = 'billing-refund-retry';
    PERFORM cron.schedule(
      'billing-refund-retry', '*/10 * * * *',
      $job$
      select net.http_post(
        url := (select decrypted_secret from vault.decrypted_secrets where name = 'billing_refund_retry_url'),
        headers := jsonb_build_object(
          'Content-Type', 'application/json',
          'x-cron-secret', coalesce((select decrypted_secret from vault.decrypted_secrets where name = 'billing_cron_secret'), '')),
        body := '{"action":"cron"}'::jsonb,
        timeout_milliseconds := 5000)
      where exists (select 1 from vault.decrypted_secrets where name = 'billing_refund_retry_url')
        and exists (select 1 from public.billing_refunds r where public._billing_refund_is_due(r));
      $job$);
  ELSE
    RAISE NOTICE 'pg_cron / pg_net missing: billing-refund-retry not scheduled (retries still happen on redelivery)';
  END IF;
END
$cron$;
