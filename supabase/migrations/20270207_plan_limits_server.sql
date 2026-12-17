-- Plan limits on the server (owner's decision, 16 Dec 2026).
--
--   Growth: 1 user, 300 bills a month.  Pro: 3 users, no bill limit.
--   Enterprise: no limits.  Free: unchanged (1 user, 100 bills a month).
--
-- Until now the caps lived only in src/lib/tenancy.js and were checked on
-- screen: the web counter invoice counted `sales` rows from the browser, and
-- the user cap was a disabled button. process_sale, the phone, the till and
-- the server checked nothing.
--
-- ONE source of truth here:
--   plan_limits(plan)            max_users / max_bills_month (NULL = no limit)
--   effective_plan_of(tenant)    the plan in effect (get_my_effective_plan's rule)
--   shop_bill_usage(tenant, m)   bills in an India calendar month
--   get_plan_usage()             used / limit / 80% warning, for the apps
--
-- WHAT IS A BILL. A non-deleted `sales` row (counter, POS, van, till,
-- appointment: every bill is one), plus a document that is a bill WITHOUT a
-- sales row: an `invoices` row with no sale_id (recurring invoices) and an
-- "Invoice only" document (estimates.doc_type = 'MANUAL_INVOICE', MB-0001).
-- An invoice that pairs with a sale (sale_id set) is the same bill and is not
-- counted twice. A VOIDED bill still counts (voiding and re-billing must not
-- give the slot back). A DELETED bill (deleted_at) does not.
-- The month is the bill's own date, in India (dates are stored as text
-- YYYY-MM-DD, already in Asia/Kolkata).
--
-- OFFLINE BILLS ARE NEVER REFUSED. A bill made offline was already handed to
-- a customer. The guard refuses a bill only when it can PROVE the bill is
-- being made online, before it was handed over:
--   * till_process_sale with offline = false          (source TILL)
--   * complete_appointment                             (source APPOINTMENT)
--   * create_invoice_only ("Invoice only")             (online-only by design)
--   * a signed-in insert of an invoice with no sale    (web createInvoice)
--   * any request that sends the header  x-bill-online: 1
-- Everything else over the limit is ACCEPTED and written to
-- plan_limit_overages, so the owner sees it:
--   * till bills marked offline, and receive_till_sales batches
--   * web/desktop POS, phone and van bills: their process_sale call is the same
--     whether it was made online or replayed from the offline queue, so the
--     server cannot tell them apart (reason CHANNEL_NOT_TOLD_APART). The apps
--     can opt in to refusal by sending x-bill-online: 1 on a call they know is
--     a live, first attempt (never on a replay).
--   * recurring invoices made by the nightly job (reason AUTOMATIC).
--
-- USERS. A login cannot be added, re-activated or moved into a shop that is at
-- its plan's user cap. A shop already above the cap keeps every user it has;
-- editing them still works.
--
-- Refusals raise check_violation with a coded message:
--   PLAN_BILL_LIMIT: ...   (support code PLAN-01)
--   PLAN_USER_LIMIT: ...   (support code PLAN-02)
--
-- Every trigger here stands aside during a shop restore (app.restoring = on).

-- ── the plan in effect, for any shop ───────────────────────────────────────
-- The body of get_my_effective_plan (20270181), with the shop as an argument.
-- Internal: not callable by the apps (it would tell anyone any shop's plan).
CREATE OR REPLACE FUNCTION public.effective_plan_of(p_tenant uuid)
RETURNS text
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path TO 'public'
AS $function$
  WITH t AS (
    SELECT plan, status, trial_end_date, plan_paid_until, plan_after_period
      FROM public.tenants
     WHERE id = p_tenant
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
REVOKE ALL ON FUNCTION public.effective_plan_of(uuid) FROM PUBLIC, anon, authenticated;

-- get_my_effective_plan keeps its signature and answer; it now reads the one rule.
CREATE OR REPLACE FUNCTION public.get_my_effective_plan()
RETURNS text
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path TO 'public'
AS $function$
  SELECT public.effective_plan_of(public.current_tenant_id());
$function$;

-- ── the limits ─────────────────────────────────────────────────────────────
-- Mirrored by PLANS in src/lib/tenancy.js (a unit test pins the two together).
-- NULL means no limit. An unknown plan is treated as FREE; STARTER is GROWTH.
CREATE OR REPLACE FUNCTION public.plan_limits(p_plan text)
RETURNS TABLE(plan text, max_users integer, max_bills_month integer)
LANGUAGE sql
IMMUTABLE
SET search_path TO 'public'
AS $function$
  SELECT k,
         CASE k WHEN 'FREE' THEN 1 WHEN 'GROWTH' THEN 1 WHEN 'PRO' THEN 3 ELSE NULL END,
         CASE k WHEN 'FREE' THEN 100 WHEN 'GROWTH' THEN 300 ELSE NULL END
    FROM (SELECT CASE
                   WHEN upper(coalesce(p_plan, '')) = 'STARTER' THEN 'GROWTH'
                   WHEN upper(coalesce(p_plan, '')) IN ('FREE','GROWTH','PRO','ENTERPRISE') THEN upper(p_plan)
                   ELSE 'FREE' END AS k) s;
$function$;
GRANT EXECUTE ON FUNCTION public.plan_limits(text) TO authenticated;

-- ── bills used in a month ──────────────────────────────────────────────────
-- p_month is 'YYYY-MM'; NULL is this month in India. Internal.
CREATE OR REPLACE FUNCTION public.shop_bill_usage(p_tenant uuid, p_month text DEFAULT NULL)
RETURNS integer
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  v_month text := COALESCE(p_month, to_char(now() AT TIME ZONE 'Asia/Kolkata', 'YYYY-MM'));
  v_from  text;
  v_to    text;
  v_n     integer;
BEGIN
  IF v_month !~ '^[0-9]{4}-[0-9]{2}$' THEN
    RAISE EXCEPTION 'shop_bill_usage: month must be YYYY-MM, got %', v_month USING ERRCODE = 'invalid_parameter_value';
  END IF;
  v_from := v_month || '-01';
  v_to   := to_char(v_from::date + interval '1 month', 'YYYY-MM-DD');
  -- Text dates compare correctly as ISO strings (a time part sorts after the day).
  SELECT (SELECT count(*) FROM public.sales s
           WHERE s.tenant_id = p_tenant AND s.deleted_at IS NULL
             AND s.date >= v_from AND s.date < v_to)
       + (SELECT count(*) FROM public.invoices i
           WHERE i.tenant_id = p_tenant AND i.sale_id IS NULL AND i.deleted_at IS NULL
             AND i.invoice_date >= v_from AND i.invoice_date < v_to)
       + (SELECT count(*) FROM public.estimates e
           WHERE e.tenant_id = p_tenant AND e.doc_type = 'MANUAL_INVOICE' AND e.deleted_at IS NULL
             AND e.estimate_date >= v_from AND e.estimate_date < v_to)
    INTO v_n;
  RETURN v_n;
END
$function$;
REVOKE ALL ON FUNCTION public.shop_bill_usage(uuid, text) FROM PUBLIC, anon, authenticated;

-- Active logins of a shop, leaving out one id (the row being written).
-- Global admins (support) never take a seat.
CREATE OR REPLACE FUNCTION public.shop_active_users(p_tenant uuid, p_except text DEFAULT NULL)
RETURNS integer
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path TO 'public'
AS $function$
  SELECT count(*)::int FROM public.users u
   WHERE u.tenant_id = p_tenant
     AND u.deleted_at IS NULL
     AND COALESCE(u.status, 'ACTIVE') = 'ACTIVE'
     AND NOT ('GLOBAL_ADMIN' = ANY (COALESCE(u.roles, '{}'::text[])))
     AND (p_except IS NULL OR u.id <> p_except);
$function$;
REVOKE ALL ON FUNCTION public.shop_active_users(uuid, text) FROM PUBLIC, anon, authenticated;

CREATE INDEX IF NOT EXISTS idx_sales_tenant_bill_date
  ON public.sales (tenant_id, date) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_invoices_tenant_unpaired_date
  ON public.invoices (tenant_id, invoice_date) WHERE sale_id IS NULL AND deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_estimates_tenant_invoice_only_date
  ON public.estimates (tenant_id, estimate_date) WHERE doc_type = 'MANUAL_INVOICE' AND deleted_at IS NULL;

-- ── bills accepted over the limit ──────────────────────────────────────────
CREATE TABLE IF NOT EXISTS public.plan_limit_overages (
  id          bigserial PRIMARY KEY,
  tenant_id   uuid NOT NULL REFERENCES public.tenants(id) ON DELETE CASCADE,
  doc_kind    text NOT NULL CHECK (doc_kind IN ('SALE', 'INVOICE', 'INVOICE_ONLY')),
  doc_id      text NOT NULL,
  bill_month  text NOT NULL,
  used_before integer NOT NULL,
  bill_limit  integer NOT NULL,
  plan        text NOT NULL,
  source_app  text,
  reason      text NOT NULL,
  created_at  timestamptz NOT NULL DEFAULT now(),
  UNIQUE (doc_kind, doc_id)
);
CREATE INDEX IF NOT EXISTS idx_plan_limit_overages_tenant_month
  ON public.plan_limit_overages (tenant_id, bill_month);
ALTER TABLE public.plan_limit_overages ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS plan_limit_overages_read ON public.plan_limit_overages;
CREATE POLICY plan_limit_overages_read ON public.plan_limit_overages
  FOR SELECT TO authenticated
  USING (tenant_id = public.current_tenant_id() OR public.is_global_admin());
REVOKE ALL ON public.plan_limit_overages FROM anon, authenticated;
GRANT SELECT ON public.plan_limit_overages TO authenticated;

-- ── the bill guard ─────────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public._plan_bill_cap_guard()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  v_kind    text;
  v_date    text;
  v_source  text;
  v_month   text;
  v_plan    text;
  v_limit   integer;
  v_used    integer;
  v_headers text;
  v_offline_marked boolean;
  v_online  boolean;
  v_reason  text;
BEGIN
  IF current_setting('app.restoring', true) = 'on' THEN
    RETURN NEW;
  END IF;

  -- NEW's fields are read inside the branch for its own table only.
  IF TG_TABLE_NAME = 'sales' THEN
    v_kind := 'SALE';
    v_date := NEW.date;
    v_source := upper(COALESCE(NEW.source_app, 'WEB'));
  ELSIF TG_TABLE_NAME = 'invoices' THEN
    IF NEW.sale_id IS NOT NULL OR NEW.deleted_at IS NOT NULL THEN
      RETURN NEW;   -- the invoice of a sale: the sale is the bill
    END IF;
    v_kind := 'INVOICE';
    v_date := NEW.invoice_date;
    v_source := CASE WHEN auth.uid() IS NULL THEN 'AUTOMATIC' ELSE 'INVOICE' END;
  ELSIF TG_TABLE_NAME = 'estimates' THEN
    IF NEW.doc_type IS DISTINCT FROM 'MANUAL_INVOICE' OR NEW.deleted_at IS NOT NULL THEN
      RETURN NEW;   -- an estimate or quotation is not a bill
    END IF;
    v_kind := 'INVOICE_ONLY';
    v_date := NEW.estimate_date;
    v_source := 'INVOICE_ONLY';
  ELSE
    RETURN NEW;
  END IF;

  SELECT l.plan, l.max_bills_month INTO v_plan, v_limit
    FROM public.plan_limits(public.effective_plan_of(NEW.tenant_id)) l;
  IF v_limit IS NULL THEN
    RETURN NEW;
  END IF;

  v_month := CASE WHEN v_date ~ '^[0-9]{4}-[0-9]{2}'
                  THEN left(v_date, 7)
                  ELSE to_char(now() AT TIME ZONE 'Asia/Kolkata', 'YYYY-MM') END;

  -- Two bills at once must not both take the last slot.
  PERFORM pg_advisory_xact_lock(hashtextextended('plan_bill_cap:' || NEW.tenant_id::text || ':' || v_month, 0));
  v_used := public.shop_bill_usage(NEW.tenant_id, v_month);
  IF v_used < v_limit THEN
    RETURN NEW;
  END IF;

  -- Over the limit. Refuse only a bill PROVEN to be made online.
  -- COALESCE: a setting never set in this session reads NULL, and NULL here
  -- would make v_online NULL, which IF treats as false: a silent pass.
  v_offline_marked :=
       COALESCE(current_setting('app.till_receive', true) = 'on', false)
    OR COALESCE(NULLIF(current_setting('app.till_offline_accept', true), '') = NEW.id, false);
  BEGIN
    v_headers := NULLIF(current_setting('request.headers', true), '')::json ->> 'x-bill-online';
  EXCEPTION WHEN others THEN
    v_headers := NULL;
  END;

  v_online := NOT v_offline_marked AND COALESCE(
       v_headers = '1'
    OR (v_kind = 'SALE' AND v_source IN ('TILL', 'APPOINTMENT'))
    OR v_kind = 'INVOICE_ONLY'
    OR (v_kind = 'INVOICE' AND v_source = 'INVOICE'), false);

  IF v_online THEN
    RAISE EXCEPTION 'PLAN_BILL_LIMIT: this shop has made % of its % bills for % on the % plan. Upgrade the plan to make more bills this month.',
      v_used, v_limit, v_month, initcap(v_plan)
      USING ERRCODE = 'check_violation',
            DETAIL  = json_build_object('code', 'PLAN-01', 'used', v_used, 'limit', v_limit,
                                        'month', v_month, 'plan', v_plan)::text,
            HINT    = 'PLAN-01';
  END IF;

  v_reason := CASE
    WHEN COALESCE(current_setting('app.till_receive', true) = 'on', false) THEN 'TILL_BATCH_OFFLINE'
    WHEN v_offline_marked THEN 'TILL_OFFLINE'
    WHEN v_source = 'AUTOMATIC' THEN 'AUTOMATIC'
    ELSE 'CHANNEL_NOT_TOLD_APART' END;

  INSERT INTO public.plan_limit_overages
    (tenant_id, doc_kind, doc_id, bill_month, used_before, bill_limit, plan, source_app, reason)
  VALUES (NEW.tenant_id, v_kind, NEW.id, v_month, v_used, v_limit, v_plan, v_source, v_reason)
  ON CONFLICT (doc_kind, doc_id) DO NOTHING;

  RETURN NEW;
END
$function$;
REVOKE ALL ON FUNCTION public._plan_bill_cap_guard() FROM PUBLIC, anon, authenticated;

-- "zz": BEFORE triggers run in name order; this one reads the row as the
-- other BEFORE triggers leave it.
DROP TRIGGER IF EXISTS trg_zz_plan_bill_cap ON public.sales;
CREATE TRIGGER trg_zz_plan_bill_cap BEFORE INSERT ON public.sales
  FOR EACH ROW EXECUTE FUNCTION public._plan_bill_cap_guard();
DROP TRIGGER IF EXISTS trg_zz_plan_bill_cap ON public.invoices;
CREATE TRIGGER trg_zz_plan_bill_cap BEFORE INSERT ON public.invoices
  FOR EACH ROW EXECUTE FUNCTION public._plan_bill_cap_guard();
DROP TRIGGER IF EXISTS trg_zz_plan_bill_cap ON public.estimates;
CREATE TRIGGER trg_zz_plan_bill_cap BEFORE INSERT ON public.estimates
  FOR EACH ROW EXECUTE FUNCTION public._plan_bill_cap_guard();

-- ── the user guard ─────────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public._plan_user_cap_guard()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  v_plan   text;
  v_max    integer;
  v_active integer;
BEGIN
  IF current_setting('app.restoring', true) = 'on' THEN
    RETURN NEW;
  END IF;
  -- Only a row that ends up an active login of a shop can take a seat.
  IF NEW.tenant_id IS NULL OR NEW.deleted_at IS NOT NULL
     OR COALESCE(NEW.status, 'ACTIVE') <> 'ACTIVE'
     OR 'GLOBAL_ADMIN' = ANY (COALESCE(NEW.roles, '{}'::text[])) THEN
    RETURN NEW;
  END IF;
  -- Already an active login of this shop: an edit, never refused. (An upsert
  -- of an existing user fires the INSERT trigger first, so look at the table.)
  IF TG_OP = 'UPDATE' THEN
    IF OLD.tenant_id = NEW.tenant_id AND OLD.deleted_at IS NULL
       AND COALESCE(OLD.status, 'ACTIVE') = 'ACTIVE' THEN
      RETURN NEW;
    END IF;
  ELSIF EXISTS (SELECT 1 FROM public.users u
                 WHERE u.id = NEW.id AND u.tenant_id = NEW.tenant_id AND u.deleted_at IS NULL
                   AND COALESCE(u.status, 'ACTIVE') = 'ACTIVE') THEN
    RETURN NEW;
  END IF;

  SELECT l.plan, l.max_users INTO v_plan, v_max
    FROM public.plan_limits(public.effective_plan_of(NEW.tenant_id)) l;
  IF v_max IS NULL THEN
    RETURN NEW;
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('plan_user_cap:' || NEW.tenant_id::text, 0));
  v_active := public.shop_active_users(NEW.tenant_id, NEW.id);
  IF v_active >= v_max THEN
    RAISE EXCEPTION 'PLAN_USER_LIMIT: the % plan allows % login%, and this shop has %. Upgrade the plan, or switch off a login first.',
      initcap(v_plan), v_max, CASE WHEN v_max = 1 THEN '' ELSE 's' END, v_active
      USING ERRCODE = 'check_violation',
            DETAIL  = json_build_object('code', 'PLAN-02', 'active', v_active, 'limit', v_max,
                                        'plan', v_plan)::text,
            HINT    = 'PLAN-02';
  END IF;
  RETURN NEW;
END
$function$;
REVOKE ALL ON FUNCTION public._plan_user_cap_guard() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_zz_plan_user_cap ON public.users;
CREATE TRIGGER trg_zz_plan_user_cap BEFORE INSERT OR UPDATE OF status, tenant_id, deleted_at, roles ON public.users
  FOR EACH ROW EXECUTE FUNCTION public._plan_user_cap_guard();

-- ── what the apps read ─────────────────────────────────────────────────────
-- One answer for every app: no client counts rows itself.
CREATE OR REPLACE FUNCTION public.get_plan_usage()
RETURNS jsonb
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  v_tenant uuid := public.current_tenant_id();
  v_plan   text;
  v_users_max integer;
  v_bills_max integer;
  v_month  text := to_char(now() AT TIME ZONE 'Asia/Kolkata', 'YYYY-MM');
  v_used   integer;
  v_active integer;
  v_over   integer;
BEGIN
  IF v_tenant IS NULL OR auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Access denied' USING ERRCODE = 'insufficient_privilege';
  END IF;
  SELECT l.plan, l.max_users, l.max_bills_month INTO v_plan, v_users_max, v_bills_max
    FROM public.plan_limits(public.effective_plan_of(v_tenant)) l;
  v_used   := public.shop_bill_usage(v_tenant, v_month);
  v_active := public.shop_active_users(v_tenant, NULL);
  SELECT count(*)::int INTO v_over FROM public.plan_limit_overages o
   WHERE o.tenant_id = v_tenant AND o.bill_month = v_month;
  RETURN jsonb_build_object(
    'plan',          v_plan,
    'month',         v_month,
    'bills_used',    v_used,
    'bills_limit',   v_bills_max,
    'bills_left',    CASE WHEN v_bills_max IS NULL THEN NULL ELSE GREATEST(0, v_bills_max - v_used) END,
    'bills_pct',     CASE WHEN v_bills_max IS NULL THEN NULL ELSE LEAST(100, round(v_used * 100.0 / v_bills_max))::int END,
    'bills_warning', v_bills_max IS NOT NULL AND v_used * 100 >= v_bills_max * 80,
    'bills_reached', v_bills_max IS NOT NULL AND v_used >= v_bills_max,
    'bills_over_limit_accepted', v_over,
    'users_active',  v_active,
    'users_limit',   v_users_max,
    'users_full',    v_users_max IS NOT NULL AND v_active >= v_users_max);
END
$function$;
REVOKE ALL ON FUNCTION public.get_plan_usage() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_plan_usage() TO authenticated;

-- For the dynamic-service edge function (service role): may this shop take
-- one more login? Asked before the auth user is made, so a refused login
-- does not leave an orphan auth account behind.
CREATE OR REPLACE FUNCTION public.plan_seat_status(p_tenant uuid)
RETURNS jsonb
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  v_plan   text;
  v_max    integer;
  v_active integer;
BEGIN
  SELECT l.plan, l.max_users INTO v_plan, v_max
    FROM public.plan_limits(public.effective_plan_of(p_tenant)) l;
  v_active := public.shop_active_users(p_tenant, NULL);
  RETURN jsonb_build_object('plan', v_plan, 'users_active', v_active, 'users_limit', v_max,
                            'full', v_max IS NOT NULL AND v_active >= v_max);
END
$function$;
REVOKE ALL ON FUNCTION public.plan_seat_status(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.plan_seat_status(uuid) TO service_role;
