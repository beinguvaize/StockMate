-- 20270181_plan_change_proration_and_expiry
-- ═══════════════════════════════════════════════════════════════════════════
-- Changing plan, plan expiry and refunds for "pay once for a year"
-- (20270172 orders, 20270173 test-mode guard; that guard is untouched).
--
-- The owner's rules, all decided here in the database:
--
--  1. UPGRADE mid-term (a higher plan while a paid period runs): pay only the
--     difference for the days left; the paid-until date does NOT move.
--        pay = (new plan price - value of current plan) x days left / days in
--              that paid period, summed over every paid period still ahead,
--              rounded DOWN to whole rupees (the customer's favour).
--     "Value of the current plan" = what was actually paid for that period
--     (billing_orders.plan_value_paise: the amount of a new/renew order, or
--     the full list price an upgrade order moved that period to). When no
--     paid order covers the period (a plan set by hand, or the stored plan no
--     longer matches the order), the CURRENT LIST PRICE of the stored plan.
--     Days are calendar days in India time (Asia/Kolkata).
--     Razorpay's minimum order is Rs 1 (100 paise): on the period's last
--     calendar day (0 days left) an upgrade is sold as a NEW full year
--     instead; any other difference under Rs 1 (only possible if prices are
--     edited to almost equal) is charged as Rs 1 and flagged minimum_applied.
--  2. NEW (free, trial, expired, or no paid-until) = full price, one year from
--     the payment. RENEW the same plan = full price, one year from the current
--     paid-until (from the payment when it has already passed). As before.
--  3. DOWNGRADE / CANCEL: no refund. tenants.plan_after_period (new, NULLABLE)
--     holds the plan the shop moves to when the paid period ends (FREE on
--     cancel). Set or undone by the owner through set_plan_after_period().
--     A lower plan cannot be BOUGHT while a higher one is paid for.
--  4. EXPIRY is enforced in two places that agree:
--       read time  get_my_effective_plan() (every server gate: RLS through
--                  has_module_access) applies the period end at once;
--       stored     apply_plan_period_ends(), pg_cron every hour, writes the
--                  result into tenants.plan so clients that read the stored
--                  plan (the phone, older desktops) agree within the hour.
--     At plan_paid_until the shop moves to plan_after_period if one is set.
--     At plan_paid_until + billing_grace_days() (3 days, owner decision) a
--     shop whose period was not renewed moves to FREE.
--     Never touched: TRIAL shops (their own rules, unchanged) and shops with
--     plan_paid_until NULL (plans set by hand, complimentary, legacy).
--     Nothing is locked: only the plan, so only which modules are open.
--  5. REFUND (issued by the owner in the Razorpay dashboard, never by code):
--     a FULL refund of an order puts the shop back to the plan, paid-until,
--     status and scheduled change it had just before that order was granted
--     (snapshotted on the order at grant time). Partial refunds change
--     nothing. Idempotent on the webhook event id and the order's status.
--
-- Every order now says what it buys (kind, from-plan and from-paid-until it
-- was priced against, paid-until it sets, the breakdown); grant_paid_plan()
-- grants exactly that, and refuses (order_stale) when the shop changed
-- between the quote and the payment, so two tabs cannot buy one upgrade twice.
--
-- Backups: billing_orders was being exported and restored with the shop's
-- books (it has tenant_id). Putting back an older file would erase newer
-- payment records, which the refund rule and the upgrade credit read. It is
-- added to shop_backup_excluded() with the new billing_plan_events, the same
-- way billing_subscriptions already is. restore_stage() skips a table that is
-- not in the list, so older files that carry billing_orders still restore.
-- New columns are all NULLABLE with no default. No trigger is added.
--
-- Signatures: billing_order_terms, billing_record_order, billing_order_for_payment
-- and grant_paid_plan keep theirs (CREATE OR REPLACE, no new overload).
-- ═══════════════════════════════════════════════════════════════════════════

-- ── Columns ─────────────────────────────────────────────────────────────────
ALTER TABLE public.tenants ADD COLUMN IF NOT EXISTS plan_after_period text;
COMMENT ON COLUMN public.tenants.plan_after_period IS
  'Plan the shop moves to when plan_paid_until passes (owner''s downgrade/cancel, 20270181). NULL = stays / lapses to FREE after grace.';

ALTER TABLE public.billing_orders
  ADD COLUMN IF NOT EXISTS kind             text,         -- new | renew | upgrade; NULL = before 20270181
  ADD COLUMN IF NOT EXISTS from_plan        text,         -- stored plan the quote was priced against
  ADD COLUMN IF NOT EXISTS from_paid_until  timestamptz,  -- paid-until the quote was priced against
  ADD COLUMN IF NOT EXISTS sets_paid_until  timestamptz,  -- renew/upgrade: the paid-until it sets (new: one year from payment)
  ADD COLUMN IF NOT EXISTS quote            jsonb,        -- the breakdown shown before paying
  ADD COLUMN IF NOT EXISTS plan_value_paise integer,      -- full value of the plan for the period it covers
  ADD COLUMN IF NOT EXISTS prev_plan        text,         -- shop state just before the grant (refund puts it back)
  ADD COLUMN IF NOT EXISTS prev_paid_until  timestamptz,
  ADD COLUMN IF NOT EXISTS prev_status      text,
  ADD COLUMN IF NOT EXISTS prev_plan_after  text,
  ADD COLUMN IF NOT EXISTS refunded_at      timestamptz,
  ADD COLUMN IF NOT EXISTS refunded_paise   integer,
  ADD COLUMN IF NOT EXISTS refund_id        text;

DO $c$
BEGIN
  ALTER TABLE public.billing_orders DROP CONSTRAINT IF EXISTS billing_orders_status_check;
  ALTER TABLE public.billing_orders ADD CONSTRAINT billing_orders_status_check
    CHECK (status IN ('created','paid','refunded'));
  ALTER TABLE public.billing_orders DROP CONSTRAINT IF EXISTS billing_orders_kind_check;
  ALTER TABLE public.billing_orders ADD CONSTRAINT billing_orders_kind_check
    CHECK (kind IS NULL OR kind IN ('new','renew','upgrade'));
END $c$;

-- ── Plan history (what changed a shop's plan, and why) ─────────────────────
CREATE TABLE IF NOT EXISTS public.billing_plan_events (
  id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  tenant_id   uuid NOT NULL REFERENCES public.tenants(id) ON DELETE CASCADE,
  kind        text NOT NULL,   -- grant | refund | change_set | change_undone | period_end | lapse
  from_plan   text,
  to_plan     text,
  detail      jsonb NOT NULL DEFAULT '{}'::jsonb,
  created_at  timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS billing_plan_events_tenant_idx ON public.billing_plan_events(tenant_id, created_at DESC);
ALTER TABLE public.billing_plan_events ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS billing_plan_events_read ON public.billing_plan_events;
CREATE POLICY billing_plan_events_read ON public.billing_plan_events
  FOR SELECT USING (tenant_id = public.current_tenant_id());

-- ── Keep billing out of shop backups (anchored on the live body) ───────────
DO $p$
DECLARE
  v_src text;
  v_old text := E'\n  ]::text[]';
  v_add text := '';
BEGIN
  SELECT prosrc INTO v_src FROM pg_proc
   WHERE proname = 'shop_backup_excluded' AND pronamespace = 'public'::regnamespace;
  IF v_src IS NULL OR (length(v_src) - length(replace(v_src, v_old, ''))) / length(v_old) <> 1 THEN
    RAISE EXCEPTION 'anchor not found exactly once in shop_backup_excluded';
  END IF;
  IF position('''billing_orders''' in v_src) = 0 THEN v_add := v_add || ', ''billing_orders'''; END IF;
  IF position('''billing_plan_events''' in v_src) = 0 THEN v_add := v_add || ', ''billing_plan_events'''; END IF;
  IF v_add <> '' THEN
    EXECUTE format($f$CREATE OR REPLACE FUNCTION public.shop_backup_excluded()
RETURNS text[] LANGUAGE sql IMMUTABLE AS %L$f$, replace(v_src, v_old, v_add || v_old));
  END IF;
END $p$;

DO $chk$
BEGIN
  IF EXISTS (SELECT 1 FROM public.shop_backup_tables()
              WHERE table_name IN ('billing_orders','billing_plan_events')) THEN
    RAISE EXCEPTION 'billing tables must not be part of a shop backup';
  END IF;
END $chk$;

-- ── Constants and small helpers ────────────────────────────────────────────
-- Days after plan_paid_until before an unrenewed shop drops to FREE.
-- OWNER DECISION (default 3). Mirrored as PLAN_GRACE_DAYS in src/lib/tenancy.js.
CREATE OR REPLACE FUNCTION public.billing_grace_days()
RETURNS integer LANGUAGE sql IMMUTABLE AS $$ SELECT 3 $$;

CREATE OR REPLACE FUNCTION public._ist_date(p_at timestamptz)
RETURNS date LANGUAGE sql IMMUTABLE AS $$ SELECT (p_at AT TIME ZONE 'Asia/Kolkata')::date $$;

-- STARTER is the legacy name of GROWTH.
CREATE OR REPLACE FUNCTION public._billing_plan_key(p_plan text)
RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE upper(coalesce(btrim(p_plan), 'FREE'))
    WHEN 'STARTER' THEN 'GROWTH' WHEN '' THEN 'FREE'
    ELSE upper(btrim(p_plan)) END
$$;

-- The shop this user OWNS (tenants.owner_id, or OWNER among their roles).
CREATE OR REPLACE FUNCTION public._billing_owner_tenant(p_user_id uuid)
RETURNS uuid
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $$
DECLARE
  v_tenant uuid; v_roles text[]; v_owner uuid;
BEGIN
  SELECT u.tenant_id, u.roles INTO v_tenant, v_roles
    FROM public.users u WHERE u.id = p_user_id::text AND u.deleted_at IS NULL;
  IF v_tenant IS NULL THEN
    RAISE EXCEPTION USING MESSAGE = 'No shop for this sign-in.', HINT = 'NOT_OWNER';
  END IF;
  SELECT t.owner_id INTO v_owner FROM public.tenants t WHERE t.id = v_tenant;
  -- COALESCE: with owner_id NULL the 20270172 test was NOT (NULL OR false),
  -- which is NULL, so IF never raised and staff of such a shop passed.
  IF NOT (COALESCE(v_owner::text = p_user_id::text, false) OR 'OWNER' = ANY(COALESCE(v_roles, '{}'))) THEN
    RAISE EXCEPTION USING MESSAGE = 'Only the shop owner can buy or change a plan.', HINT = 'NOT_OWNER';
  END IF;
  RETURN v_tenant;
END;
$$;

-- ── THE price rule ──────────────────────────────────────────────────────────
-- What buying p_plan costs this shop at p_now, and what it buys. Pure read.
-- refused (amount_paise NULL) when it cannot be bought online:
--   DOWNGRADE_SCHEDULE  a lower plan while a higher one is paid for
--   MANAGED_PLAN        a lower plan than one set up by hand (no paid-until)
CREATE OR REPLACE FUNCTION public._billing_quote(p_tenant uuid, p_plan text, p_now timestamptz DEFAULT now())
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $$
DECLARE
  v_price   public.billing_plan_prices%ROWTYPE;
  v_t       public.tenants%ROWTYPE;
  v_cur     text;
  v_cur_price integer;
  v_P       timestamptz;
  v_today   date := public._ist_date(p_now);
  v_kind    text;
  v_refused text;
  v_segs    jsonb := '[]'::jsonb;
  v_new_x   numeric := 0;
  v_old_x   numeric := 0;
  v_rem_all integer := 0;
  v_pay     integer;
  v_newpart integer;
  v_credit  integer := 0;
  v_until   timestamptz;
  v_min     boolean := false;
  v_max_end timestamptz;
  r         record;
  v_uplan   text;
  v_uval    integer;
  v_splan   text;
  v_sval    integer;
  v_basis   text;
  v_days    integer;
  v_rem     integer;
BEGIN
  SELECT * INTO v_price FROM public.billing_plan_prices WHERE plan = upper(btrim(COALESCE(p_plan, '')));
  IF NOT FOUND THEN
    RAISE EXCEPTION USING MESSAGE = 'That is not a plan that can be bought.', HINT = 'BAD_PLAN';
  END IF;
  SELECT * INTO v_t FROM public.tenants WHERE id = p_tenant;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING MESSAGE = 'No shop for this sign-in.', HINT = 'NOT_OWNER';
  END IF;

  v_cur := public._billing_plan_key(v_t.plan);
  v_P   := v_t.plan_paid_until;
  SELECT amount_paise INTO v_cur_price FROM public.billing_plan_prices WHERE plan = v_cur;

  IF v_t.status = 'TRIAL' OR v_cur = 'FREE' OR v_P IS NULL OR v_P <= p_now THEN
    v_kind := 'new';
    IF v_t.status IS DISTINCT FROM 'TRIAL' AND v_P IS NULL AND v_cur <> 'FREE'
       AND public.plan_rank(v_price.plan) < public.plan_rank(v_cur) THEN
      v_refused := 'MANAGED_PLAN';
    END IF;
  ELSIF v_cur = v_price.plan THEN
    v_kind := 'renew';
  ELSIF public.plan_rank(v_price.plan) > public.plan_rank(v_cur) THEN
    v_kind := 'upgrade';
  ELSE
    v_kind := 'downgrade';
    v_refused := 'DOWNGRADE_SCHEDULE';
  END IF;

  IF v_kind = 'upgrade' THEN
    -- The paid periods still ahead, from the shop's own paid orders. They must
    -- end exactly at the stored paid-until, or the record is not the whole
    -- story (a date set by hand) and the list price is used instead.
    SELECT max(period_end) INTO v_max_end FROM public.billing_orders
     WHERE tenant_id = p_tenant AND status = 'paid'
       AND COALESCE(kind, 'new') IN ('new','renew') AND period_end > p_now;

    IF v_max_end IS NOT NULL AND v_max_end = v_P THEN
      FOR r IN
        SELECT b.id, b.period_start, b.period_end, b.plan,
               COALESCE(b.plan_value_paise, b.amount_paise) AS val
          FROM public.billing_orders b
         WHERE b.tenant_id = p_tenant AND b.status = 'paid'
           AND COALESCE(b.kind, 'new') IN ('new','renew') AND b.period_end > p_now
         ORDER BY b.period_end
      LOOP
        -- An earlier upgrade over this period moved its value up.
        v_uplan := NULL; v_uval := NULL;
        SELECT u.plan, (seg->>'to_value_paise')::int INTO v_uplan, v_uval
          FROM public.billing_orders u, jsonb_array_elements(COALESCE(u.quote->'segments', '[]'::jsonb)) seg
         WHERE u.tenant_id = p_tenant AND u.kind = 'upgrade' AND u.status = 'paid'
           AND seg->>'order_id' = r.id::text
         ORDER BY u.paid_at DESC LIMIT 1;
        v_splan := COALESCE(v_uplan, r.plan);
        v_sval  := COALESCE(v_uval, r.val);
        v_basis := 'paid';
        IF v_splan IS DISTINCT FROM v_cur THEN
          v_sval := v_cur_price; v_basis := 'list_price';
        END IF;
        v_segs := v_segs || jsonb_build_array(jsonb_build_object(
          'order_id', r.id, 'start', r.period_start, 'end', r.period_end,
          'from_value_paise', v_sval, 'to_value_paise', v_price.amount_paise, 'basis', v_basis));
      END LOOP;
    ELSE
      v_segs := jsonb_build_array(jsonb_build_object(
        'order_id', NULL, 'start', v_P - make_interval(months => v_price.period_months), 'end', v_P,
        'from_value_paise', v_cur_price, 'to_value_paise', v_price.amount_paise, 'basis', 'list_price'));
    END IF;

    -- Days left / days in the period, calendar days in India time.
    SELECT COALESCE(jsonb_agg(s || jsonb_build_object('days', d.days, 'days_left', d.rem)), '[]'::jsonb),
           COALESCE(sum(d.rem), 0),
           COALESCE(sum(CASE WHEN d.days > 0 THEN (s->>'to_value_paise')::numeric * d.rem / d.days ELSE 0 END), 0),
           COALESCE(sum(CASE WHEN d.days > 0 THEN (s->>'from_value_paise')::numeric * d.rem / d.days ELSE 0 END), 0)
      INTO v_segs, v_rem_all, v_new_x, v_old_x
      FROM jsonb_array_elements(v_segs) s,
           LATERAL (SELECT public._ist_date((s->>'end')::timestamptz) - public._ist_date((s->>'start')::timestamptz) AS days,
                           greatest(0, public._ist_date((s->>'end')::timestamptz)
                                       - greatest(v_today, public._ist_date((s->>'start')::timestamptz))) AS rem) d;

    IF v_rem_all = 0 THEN
      -- The period ends today: nothing left to prorate. Sold as a new year.
      v_kind := 'new'; v_segs := '[]'::jsonb;
    ELSE
      v_pay     := (floor((v_new_x - v_old_x) / 100) * 100)::int;
      v_newpart := (floor(v_new_x / 100) * 100)::int;
      IF v_pay < 100 THEN v_pay := 100; v_min := true; END IF;
      v_credit  := greatest(v_newpart - v_pay, 0);
      v_until   := v_P;
    END IF;
  END IF;

  IF v_kind = 'new' THEN
    v_pay := v_price.amount_paise; v_newpart := v_pay; v_credit := 0;
    v_until := p_now + make_interval(months => v_price.period_months);
  ELSIF v_kind = 'renew' THEN
    v_pay := v_price.amount_paise; v_newpart := v_pay; v_credit := 0;
    v_until := v_P + make_interval(months => v_price.period_months);
  ELSIF v_kind = 'downgrade' THEN
    v_pay := NULL; v_newpart := NULL; v_credit := NULL; v_until := NULL;
  END IF;
  IF v_refused IS NOT NULL THEN v_pay := NULL; END IF;

  RETURN jsonb_build_object(
    'tenant_id', p_tenant, 'plan', v_price.plan, 'currency', v_price.currency,
    'kind', v_kind, 'refused', v_refused,
    'from_plan', upper(COALESCE(v_t.plan, 'FREE')), 'from_paid_until', v_P,
    'plan_after_period', v_t.plan_after_period,
    'list_price_paise', v_price.amount_paise,
    'new_part_paise', v_newpart, 'credit_paise', v_credit, 'amount_paise', v_pay,
    'days_left', CASE WHEN v_kind = 'upgrade' THEN v_rem_all END,
    'valid_until', v_until, 'period_months', v_price.period_months,
    'minimum_applied', v_min, 'segments', v_segs);
END;
$$;

-- ── Who may buy, and for how much (same signature as 20270172) ─────────────
CREATE OR REPLACE FUNCTION public.billing_order_terms(p_user_id uuid, p_plan text)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.billing_plan_prices WHERE plan = upper(btrim(COALESCE(p_plan, ''))))
  THEN
    RAISE EXCEPTION USING MESSAGE = 'That is not a plan that can be bought.', HINT = 'BAD_PLAN';
  END IF;
  RETURN public._billing_quote(public._billing_owner_tenant(p_user_id), p_plan, now());
END;
$$;

-- The Upgrade dialog's breakdown, for the signed-in owner. The same rule
-- create-order charges by; showing it costs nothing and grants nothing.
CREATE OR REPLACE FUNCTION public.get_plan_quote(p_plan text)
RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
AS $$ SELECT public.billing_order_terms(auth.uid(), p_plan) $$;

-- ── Store the pending order, with what it buys (same signature) ────────────
CREATE OR REPLACE FUNCTION public.billing_record_order(
  p_user_id uuid, p_plan text, p_razorpay_order_id text, p_amount_paise integer,
  p_currency text, p_mode text)
RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
  v_q  jsonb := public.billing_order_terms(p_user_id, p_plan);
  v_id uuid;
BEGIN
  IF v_q->>'refused' IS NOT NULL THEN
    RAISE EXCEPTION USING MESSAGE = 'This plan cannot be bought online right now.', HINT = v_q->>'refused';
  END IF;
  IF p_amount_paise IS DISTINCT FROM (v_q->>'amount_paise')::int THEN
    RAISE EXCEPTION USING MESSAGE = 'Order amount does not match the price.', HINT = 'AMOUNT_MISMATCH';
  END IF;
  INSERT INTO public.billing_orders (
    tenant_id, plan, amount_paise, currency, mode, razorpay_order_id, created_by,
    kind, from_plan, from_paid_until, sets_paid_until, quote)
  VALUES (
    (v_q->>'tenant_id')::uuid, v_q->>'plan', p_amount_paise,
    COALESCE(p_currency, 'INR'), COALESCE(p_mode, 'test'), p_razorpay_order_id, p_user_id,
    v_q->>'kind', v_q->>'from_plan', (v_q->>'from_paid_until')::timestamptz,
    CASE WHEN v_q->>'kind' IN ('renew','upgrade') THEN (v_q->>'valid_until')::timestamptz END,
    v_q)
  RETURNING id INTO v_id;
  RETURN v_id;
END;
$$;

-- ── An order, only for the caller's own shop (same signature) ──────────────
CREATE OR REPLACE FUNCTION public.billing_order_for_payment(p_user_id uuid, p_razorpay_order_id text)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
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
    'razorpay_payment_id', v_o.razorpay_payment_id, 'period_end', v_o.period_end,
    'kind', v_o.kind);
END;
$$;

-- ── THE grant (same signature as 20270173; the test-mode guard is kept) ────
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
  v_value  integer;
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

  IF v_o.status = 'refunded' THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'order_refunded', 'tenant_id', v_o.tenant_id);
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
    -- paid-until moved since (another order paid, a period ended, a change
    -- applied), it is not granted: reported, to be refunded by hand.
    IF upper(COALESCE(v_t.plan, 'FREE')) IS DISTINCT FROM v_o.from_plan
       OR v_t.plan_paid_until IS DISTINCT FROM v_o.from_paid_until THEN
      RETURN jsonb_build_object('ok', false, 'reason', 'order_stale', 'tenant_id', v_o.tenant_id);
    END IF;
    IF v_o.kind = 'new' THEN
      v_start := now();
      v_end := v_start + make_interval(months => v_months);
    ELSIF v_o.kind = 'renew' THEN
      v_start := greatest(v_o.from_paid_until, now());
      v_end := v_start + make_interval(months => v_months);
    ELSE -- upgrade: the paid-until does not move
      IF v_o.from_paid_until IS NULL OR v_o.from_paid_until <= now() THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'period_ended', 'tenant_id', v_o.tenant_id);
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

  -- A shop on its trial becomes ACTIVE: get_my_effective_plan drops a TRIAL
  -- shop to FREE when the trial ends, which must not happen to one that paid.
  -- A purchase replaces any scheduled downgrade.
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

-- ── Refund: a FULL refund undoes that order's grant ────────────────────────
-- Called by the signature-checked webhook on refund.processed. p_refunded_paise
-- is the payment's total refunded so far. Never issues a refund itself.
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
    -- Partial: nothing changes. The event row above is the log.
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
  -- Only the shop's latest grant can be undone cleanly; anything later (or a
  -- change since) is left for a person to sort out.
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

-- ── Downgrade / cancel at period end (the owner, from Plan & billing) ──────
-- p_plan: a LOWER plan, or FREE to cancel; NULL undoes a scheduled change.
CREATE OR REPLACE FUNCTION public.set_plan_after_period(p_plan text)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
  v_tenant uuid := public._billing_owner_tenant(auth.uid());
  v_t   public.tenants%ROWTYPE;
  v_new text;
BEGIN
  SELECT * INTO v_t FROM public.tenants WHERE id = v_tenant FOR UPDATE;
  IF p_plan IS NULL THEN
    IF v_t.plan_after_period IS NOT NULL THEN
      UPDATE public.tenants SET plan_after_period = NULL, updated_at = now() WHERE id = v_tenant;
      INSERT INTO public.billing_plan_events (tenant_id, kind, from_plan, to_plan, detail)
      VALUES (v_tenant, 'change_undone', v_t.plan, v_t.plan_after_period,
              jsonb_build_object('by', auth.uid(), 'paid_until', v_t.plan_paid_until));
    END IF;
  ELSE
    v_new := upper(btrim(p_plan));
    IF v_new NOT IN ('FREE','GROWTH','PRO','ENTERPRISE') THEN
      RAISE EXCEPTION USING MESSAGE = 'That is not a plan.', HINT = 'BAD_PLAN';
    END IF;
    IF v_t.status = 'TRIAL' OR v_t.plan_paid_until IS NULL OR v_t.plan_paid_until <= now() THEN
      RAISE EXCEPTION USING MESSAGE = 'There is no paid period running to change at its end.', HINT = 'NO_PAID_PERIOD';
    END IF;
    IF public.plan_rank(v_new) >= public.plan_rank(public._billing_plan_key(v_t.plan)) THEN
      RAISE EXCEPTION USING MESSAGE = 'Pick a lower plan. To move up, upgrade now.', HINT = 'NOT_LOWER';
    END IF;
    UPDATE public.tenants SET plan_after_period = v_new, updated_at = now() WHERE id = v_tenant;
    INSERT INTO public.billing_plan_events (tenant_id, kind, from_plan, to_plan, detail)
    VALUES (v_tenant, 'change_set', v_t.plan, v_new,
            jsonb_build_object('by', auth.uid(), 'paid_until', v_t.plan_paid_until));
  END IF;
  SELECT * INTO v_t FROM public.tenants WHERE id = v_tenant;
  RETURN jsonb_build_object('plan', v_t.plan, 'plan_paid_until', v_t.plan_paid_until,
    'plan_after_period', v_t.plan_after_period);
END;
$$;

-- ── Period ends, written into the stored plan (pg_cron, hourly) ────────────
CREATE OR REPLACE FUNCTION public.apply_plan_period_ends(p_now timestamptz DEFAULT now())
RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
  r     record;
  v_to  text;
  v_n   integer := 0;
  v_grace interval := make_interval(days => public.billing_grace_days());
BEGIN
  FOR r IN
    SELECT id, plan, plan_after_period, plan_paid_until FROM public.tenants
     WHERE plan_paid_until IS NOT NULL                 -- never a hand-set plan
       AND status IS DISTINCT FROM 'TRIAL'             -- trials keep their own rule
       AND ((plan_after_period IS NOT NULL AND plan_paid_until <= p_now)
         OR (upper(COALESCE(plan, 'FREE')) <> 'FREE' AND plan_paid_until + v_grace <= p_now))
     FOR UPDATE
  LOOP
    v_to := upper(COALESCE(r.plan, 'FREE'));
    IF r.plan_after_period IS NOT NULL AND r.plan_paid_until <= p_now THEN
      v_to := upper(r.plan_after_period);
    END IF;
    IF v_to <> 'FREE' AND r.plan_paid_until + v_grace <= p_now THEN
      v_to := 'FREE';
    END IF;
    UPDATE public.tenants SET plan = v_to, plan_after_period = NULL, updated_at = now() WHERE id = r.id;
    INSERT INTO public.billing_plan_events (tenant_id, kind, from_plan, to_plan, detail)
    VALUES (r.id, CASE WHEN r.plan_after_period IS NOT NULL THEN 'period_end' ELSE 'lapse' END,
            r.plan, v_to, jsonb_build_object('paid_until', r.plan_paid_until, 'chosen', r.plan_after_period));
    v_n := v_n + 1;
  END LOOP;
  RETURN v_n;
END;
$$;

-- ── The plan in effect, as every server gate sees it ───────────────────────
-- Trial rules exactly as 20260904. New: a PAID period (plan_paid_until set,
-- not a trial) ends: at paid-until the scheduled plan applies; at paid-until +
-- grace an unrenewed shop is FREE. NULL paid-until is never touched.
-- Mirrored by effectivePlan() in src/lib/tenancy.js.
CREATE OR REPLACE FUNCTION public.get_my_effective_plan()
RETURNS text
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path TO 'public'
AS $function$
  WITH t AS (
    SELECT plan, status, trial_end_date, plan_paid_until, plan_after_period
      FROM public.tenants
     WHERE id = public.current_tenant_id()
     LIMIT 1
  ), k AS (
    SELECT t.*,
           CASE WHEN upper(coalesce(t.plan,'FREE'))
                     IN ('FREE','GROWTH','PRO','ENTERPRISE')
                THEN upper(t.plan) ELSE 'FREE' END AS known,
           k0.paid AS paid
      FROM t, LATERAL (SELECT t.status IS DISTINCT FROM 'TRIAL' AND t.plan_paid_until IS NOT NULL AS paid) k0
  )
  SELECT CASE
    WHEN k.paid AND now() >= k.plan_paid_until + make_interval(days => public.billing_grace_days())
      THEN 'FREE'
    WHEN k.paid AND k.plan_after_period IS NOT NULL AND now() >= k.plan_paid_until
      THEN CASE WHEN upper(k.plan_after_period) IN ('FREE','GROWTH','PRO','ENTERPRISE')
                THEN upper(k.plan_after_period) ELSE 'FREE' END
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

-- ── Who may call what ──────────────────────────────────────────────────────
REVOKE ALL ON FUNCTION public._billing_quote(uuid, text, timestamptz) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public._billing_owner_tenant(uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.revert_paid_plan(text, integer, text, text, jsonb, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.apply_plan_period_ends(timestamptz) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.get_plan_quote(text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.set_plan_after_period(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public._billing_quote(uuid, text, timestamptz) TO service_role;
GRANT EXECUTE ON FUNCTION public._billing_owner_tenant(uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.revert_paid_plan(text, integer, text, text, jsonb, text) TO service_role;
GRANT EXECUTE ON FUNCTION public.apply_plan_period_ends(timestamptz) TO service_role;
GRANT EXECUTE ON FUNCTION public.get_plan_quote(text) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.set_plan_after_period(text) TO authenticated, service_role;
-- Re-stated for the replaced functions (CREATE OR REPLACE keeps grants, but
-- say it so a fresh database agrees).
REVOKE ALL ON FUNCTION public.billing_order_terms(uuid, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.billing_record_order(uuid, text, text, integer, text, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.billing_order_for_payment(uuid, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.grant_paid_plan(text, text, integer, text, text, jsonb, text, uuid[]) FROM PUBLIC, anon, authenticated;

-- ── The hourly job ─────────────────────────────────────────────────────────
DO $cron$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_cron') THEN
    PERFORM cron.unschedule(jobid) FROM cron.job WHERE jobname = 'plan-period-ends';
    PERFORM cron.schedule('plan-period-ends', '7 * * * *', 'SELECT public.apply_plan_period_ends()');
  ELSE
    RAISE NOTICE 'pg_cron missing: plan-period-ends not scheduled (the read-time rule still applies)';
  END IF;
END $cron$;
