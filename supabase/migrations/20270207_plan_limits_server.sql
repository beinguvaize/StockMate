-- Plan limits on the server (owner's decision, 16 Dec 2026).
--
--   Growth: 1 user, 300 bills a month.  Pro: 3 users, no bill limit.
--   Enterprise: no limits.
--   Free: 1 user / 100 bills are SHOWN, but NOT enforced here (Director, 17 Dec
--   2026): Free was never in the owner's spec, and Free is where lapsed trials
--   and lapsed paid shops land. The coming "plan ended" lock replaces it.
--
-- Until now the caps lived only in src/lib/tenancy.js and were checked on
-- screen. process_sale, the phone, the till and the server checked nothing.
--
-- ONE source of truth here:
--   plan_limits(plan)            max_users / max_bills_month / enforced
--   limits_plan_of(tenant)       the plan in effect, for LIMITS (STARTER = GROWTH)
--   effective_plan_of(tenant)    the plan in effect, exactly as
--                                get_my_effective_plan has always answered
--   bill_month(date, created)    the India month a bill belongs to
--   shop_bill_usage(tenant, m)   bills in an India calendar month
--   get_plan_usage()             used / limit / 80% warning, for the apps
--
-- WHAT IS A BILL. A non-deleted `sales` row (counter, POS, van, till,
-- appointment), plus a bill WITHOUT a sales row: an `invoices` row with no
-- sale_id (recurring invoices) and an "Invoice only" document
-- (estimates.doc_type = 'MANUAL_INVOICE'). The invoice of a sale is the same
-- bill and is not counted twice. A VOIDED bill still counts (voiding and
-- re-billing must not give the slot back). A DELETED bill does not.
--
-- THE MONTH. The bill's own date in India. A plain YYYY-MM-DD (or a date and
-- time with no zone) is already India time and is read as written. A value
-- that carries a zone (2026-11-30T20:00:00.000Z) is converted to Asia/Kolkata
-- (that one is 1 Dec). A NULL or unreadable date falls back to when the row
-- was written (created_at, in India): the current month when it is checked,
-- and the same month whenever it is counted later.
--
-- OFFLINE BILLS ARE NEVER REFUSED. A bill made offline was already handed to
-- a customer. Over the limit, the guard refuses a bill only when it can PROVE
-- the bill is being made online, before it was handed over:
--   * till_process_sale with offline = false          (source TILL)
--   * complete_appointment                             (source APPOINTMENT)
--   * create_invoice_only ("Invoice only")             (online-only by design)
--   * a signed-in insert of an invoice with no sale    (web createInvoice)
--   * any request with the header  x-bill-online: 1   (the phone sends it on
--     the direct first attempt only, never on a queued replay)
-- Everything else over the limit is ACCEPTED and written to
-- plan_limit_overages, so the owner sees it:
--   * till bills marked offline, and receive_till_sales batches
--   * web/desktop POS and van bills, and phone bills sent from the queue:
--     reason CHANNEL_NOT_TOLD_APART
--   * recurring invoices made by the nightly job (reason AUTOMATIC).
--
-- USERS. A row is a counted login when it is in a shop, not deleted, not a
-- platform admin (roles contain exactly 'GLOBAL_ADMIN'), and its status is
-- anything but INACTIVE (whitespace removed, any case). NULL, empty, PENDING
-- and look-alike spellings all count: only a deliberate INACTIVE frees a seat. Any change that
-- turns a row that was NOT counted in this shop into one that is (new login,
-- status back to active, un-delete, moved from another shop, a role change
-- away from GLOBAL_ADMIN) is checked as a new seat. A shop already above the
-- cap keeps every login it has; edits that change nothing about counting are
-- never refused.
--
-- Refusals raise check_violation with a coded message:
--   PLAN_BILL_LIMIT: ...   (support code PLAN-01)
--   PLAN_USER_LIMIT: ...   (support code PLAN-02)
--
-- INDEXES. This migration builds none (a plain CREATE INDEX on sales takes a
-- SHARE lock that stops every sale while it builds). It works without them,
-- only slower per bill (the shop's whole history is read). Build them, before
-- or after this migration, outside a transaction with
-- supabase/manual/20270207_plan_limits_indexes.concurrently.sql: per table one
-- (tenant_id, date) index for the month's range and one tiny partial index
-- of the rows with a NULL / unreadable date.
--
-- Every trigger here stands aside during a shop restore (app.restoring = on).

-- One transaction, so SET LOCAL holds when the file is run with
-- `supabase db query -f` too. Give up rather than queue behind a long lock.
BEGIN;
SET LOCAL lock_timeout = '10s';

-- ── the plan in effect ─────────────────────────────────────────────────────
-- The rule of get_my_effective_plan (20270181), with the shop as an argument.
-- p_starter_is_growth: the legacy STARTER plan (any case) is read as GROWTH.
-- get_my_effective_plan never did that (STARTER was an unknown plan, so FREE),
-- and it still does not: only the LIMITS read it as GROWTH, as the web does.
CREATE OR REPLACE FUNCTION public._effective_plan_core(p_tenant uuid, p_starter_is_growth boolean)
RETURNS text
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path TO 'public'
AS $function$
  WITH t AS (
    SELECT CASE WHEN p_starter_is_growth AND upper(btrim(plan)) = 'STARTER' THEN 'GROWTH' ELSE plan END AS plan,
           status, trial_end_date, plan_paid_until,
           CASE WHEN p_starter_is_growth AND upper(btrim(plan_after_period)) = 'STARTER' THEN 'GROWTH'
                ELSE plan_after_period END AS plan_after_period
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
REVOKE ALL ON FUNCTION public._effective_plan_core(uuid, boolean) FROM PUBLIC, anon, authenticated;

-- What get_my_effective_plan has always answered (feature gates). Internal.
CREATE OR REPLACE FUNCTION public.effective_plan_of(p_tenant uuid)
RETURNS text
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path TO 'public'
AS $function$
  SELECT public._effective_plan_core(p_tenant, false);
$function$;
REVOKE ALL ON FUNCTION public.effective_plan_of(uuid) FROM PUBLIC, anon, authenticated;

-- The plan the LIMITS follow. Internal.
CREATE OR REPLACE FUNCTION public.limits_plan_of(p_tenant uuid)
RETURNS text
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path TO 'public'
AS $function$
  SELECT public._effective_plan_core(p_tenant, true);
$function$;
REVOKE ALL ON FUNCTION public.limits_plan_of(uuid) FROM PUBLIC, anon, authenticated;

-- Same signature, same answer as before; it now reads the one rule.
CREATE OR REPLACE FUNCTION public.get_my_effective_plan()
RETURNS text
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path TO 'public'
AS $function$
  SELECT public.effective_plan_of(public.current_tenant_id());
$function$;

-- ── the limits ─────────────────────────────────────────────────────────────
-- Mirrored by PLANS in src/lib/tenancy.js (tenancy.limits.test.js reads the
-- two CASE lines below). NULL = no limit. `enforced` = the server refuses and
-- flags; FREE's numbers are for display only (see the header).
-- An unknown plan is FREE; STARTER (any case) is GROWTH.
-- (DROP first: an earlier draft of this function on DEV had three columns.)
DROP FUNCTION IF EXISTS public.plan_limits(text);
CREATE FUNCTION public.plan_limits(p_plan text)
RETURNS TABLE(plan text, max_users integer, max_bills_month integer, enforced boolean)
LANGUAGE sql
IMMUTABLE
SET search_path TO 'public'
AS $function$
  SELECT k,
         CASE k WHEN 'FREE' THEN 1 WHEN 'GROWTH' THEN 1 WHEN 'PRO' THEN 3 ELSE NULL END,
         CASE k WHEN 'FREE' THEN 100 WHEN 'GROWTH' THEN 300 ELSE NULL END,
         k <> 'FREE'
    FROM (SELECT CASE
                   WHEN upper(btrim(coalesce(p_plan, ''))) = 'STARTER' THEN 'GROWTH'
                   WHEN upper(btrim(coalesce(p_plan, ''))) IN ('FREE','GROWTH','PRO','ENTERPRISE')
                     THEN upper(btrim(p_plan))
                   ELSE 'FREE' END AS k) s;
$function$;
-- Called only by the DEFINER functions below (they run as the owner).
REVOKE ALL ON FUNCTION public.plan_limits(text) FROM PUBLIC, anon, authenticated;

-- ── the month of a bill ────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public.bill_month(p_date text, p_created timestamptz)
RETURNS text
LANGUAGE plpgsql
STABLE
SET search_path TO 'public'
AS $function$
DECLARE
  v text := btrim(p_date);
  r text;
BEGIN
  -- A year outside 1900-2999 is not a real bill date: placed by created_at,
  -- never an exception (a refused queued bill would jam its queue forever).
  IF v !~ '^(19|2[0-9])[0-9]{2}-' THEN
    NULL;
  ELSIF v ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}[T ][0-9]{2}:[0-9]{2}(:[0-9]{2}(\.[0-9]+)?)?\s*(Z|z|[+-][0-9]{2}(:?[0-9]{2})?)$' THEN
    BEGIN
      r := to_char(v::timestamptz AT TIME ZONE 'Asia/Kolkata', 'YYYY-MM');
      -- converting can cross a year edge (2999-12-31T23:00-12:00 -> 3000-01)
      IF r ~ '^(19|2[0-9])[0-9]{2}-' THEN
        RETURN r;
      END IF;
    EXCEPTION WHEN others THEN
      NULL;
    END;
  ELSIF v ~ '^[0-9]{4}-(0[1-9]|1[0-2])-[0-9]{2}' THEN
    RETURN left(v, 7);
  END IF;
  RETURN to_char(COALESCE(p_created, now()) AT TIME ZONE 'Asia/Kolkata', 'YYYY-MM');
END
$function$;
REVOKE ALL ON FUNCTION public.bill_month(text, timestamptz) FROM PUBLIC, anon, authenticated;

-- ── bills used in a month ──────────────────────────────────────────────────
-- Is this date one that bill_month() places by created_at, or might place
-- outside the text range below? NULL, empty, not starting with YYYY-MM-DD
-- (year 1900-2999, month 01-12), or a zoned value that does not parse.
-- CHANGING THIS FUNCTION invalidates the three odd-date partial indexes in
-- supabase/manual/20270207_plan_limits_indexes.concurrently.sql: drop and
-- rebuild them (CONCURRENTLY) after any change. Every other value's
-- month is read from the text itself (as written, or converted to India
-- time, which moves it by less than a day), so a one-day-wide text range
-- around the month finds all of them through the (tenant_id, date) index.
-- Postgres takes zone offsets up to about +-15:59; with India's +05:30 that
-- moves the date by under 24 hours, so a parsed zoned value's India date is
-- always within one day of its text date, inside the range.
-- IMMUTABLE is true here: the only cast is of a value that carries its own
-- zone, in ISO order, converted to the fixed Asia/Kolkata zone, so neither
-- TimeZone nor DateStyle changes the answer. The
-- partial "odd date" indexes in the manual file depend on it.
CREATE OR REPLACE FUNCTION public._bill_date_odd(p_date text)
RETURNS boolean
LANGUAGE plpgsql
IMMUTABLE
SET search_path TO 'public'
AS $function$
DECLARE
  v text := btrim(p_date);
BEGIN
  IF p_date IS NULL OR p_date !~ '^(19|2[0-9])[0-9]{2}-(0[1-9]|1[0-2])-[0-9]{2}' THEN
    RETURN true;   -- also any year outside 1900-2999 (bill_month places it by created_at)
  END IF;
  IF v ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}[T ][0-9]{2}:[0-9]{2}(:[0-9]{2}(\.[0-9]+)?)?\s*(Z|z|[+-][0-9]{2}(:?[0-9]{2})?)$' THEN
    BEGIN
      IF to_char(v::timestamptz AT TIME ZONE 'Asia/Kolkata', 'YYYY') !~ '^(19|2[0-9])[0-9]{2}$' THEN
        RETURN true;   -- converts across the 1900 / 3000 edge: placed by created_at
      END IF;
    EXCEPTION WHEN others THEN
      RETURN true;
    END;
  END IF;
  RETURN false;
END
$function$;
-- Postgres works out an index predicate with the rights of whoever writes the
-- row, so a signed-in login that writes sales, invoices or estimates directly
-- (the phone, the web) must be able to run it, or the write is refused with
-- 42501 once the odd-date indexes exist. It reads no table and answers only
-- about the text it is given. anon never gets a row past row security.
REVOKE ALL ON FUNCTION public._bill_date_odd(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public._bill_date_odd(text) TO authenticated, service_role;

-- p_month is 'YYYY-MM'; NULL is this month in India. Internal.
-- Two counts per table, so the planner can use an index for each:
--   well-formed dates   text range one day either side of the month, on the
--                       (tenant_id, date) partial index; bill_month() decides
--   odd dates           the shop's few NULL / unreadable dates, on a partial
--                       index of exactly those rows; placed by created_at
-- The answer is bill_month(date, created_at) = month for every row, as before.
CREATE OR REPLACE FUNCTION public.shop_bill_usage(p_tenant uuid, p_month text DEFAULT NULL)
RETURNS integer
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  v_month text := COALESCE(p_month, to_char(now() AT TIME ZONE 'Asia/Kolkata', 'YYYY-MM'));
  v_lo    text;
  v_hi    text;
  v_n     integer;
BEGIN
  IF v_month !~ '^(19|2[0-9])[0-9]{2}-(0[1-9]|1[0-2])$' THEN
    RAISE EXCEPTION 'shop_bill_usage: month must be YYYY-MM, got %', v_month USING ERRCODE = 'invalid_parameter_value';
  END IF;
  v_lo := to_char((v_month || '-01')::date - 1, 'YYYY-MM-DD');
  v_hi := to_char((v_month || '-01')::date + interval '1 month' + interval '1 day', 'YYYY-MM-DD');
  SELECT (SELECT count(*) FROM public.sales s
           WHERE s.tenant_id = p_tenant AND s.deleted_at IS NULL
             AND s.date >= v_lo AND s.date < v_hi
             AND NOT public._bill_date_odd(s.date)
             AND public.bill_month(s.date, s.created_at) = v_month)
       + (SELECT count(*) FROM public.sales s
           WHERE s.tenant_id = p_tenant AND s.deleted_at IS NULL
             AND public._bill_date_odd(s.date)
             AND public.bill_month(s.date, s.created_at) = v_month)
       + (SELECT count(*) FROM public.invoices i
           WHERE i.tenant_id = p_tenant AND i.sale_id IS NULL AND i.deleted_at IS NULL
             AND i.invoice_date >= v_lo AND i.invoice_date < v_hi
             AND NOT public._bill_date_odd(i.invoice_date)
             AND public.bill_month(i.invoice_date, i.created_at) = v_month)
       + (SELECT count(*) FROM public.invoices i
           WHERE i.tenant_id = p_tenant AND i.sale_id IS NULL AND i.deleted_at IS NULL
             AND public._bill_date_odd(i.invoice_date)
             AND public.bill_month(i.invoice_date, i.created_at) = v_month)
       + (SELECT count(*) FROM public.estimates e
           WHERE e.tenant_id = p_tenant AND e.doc_type = 'MANUAL_INVOICE' AND e.deleted_at IS NULL
             AND e.estimate_date >= v_lo AND e.estimate_date < v_hi
             AND NOT public._bill_date_odd(e.estimate_date)
             AND public.bill_month(e.estimate_date, e.created_at) = v_month)
       + (SELECT count(*) FROM public.estimates e
           WHERE e.tenant_id = p_tenant AND e.doc_type = 'MANUAL_INVOICE' AND e.deleted_at IS NULL
             AND public._bill_date_odd(e.estimate_date)
             AND public.bill_month(e.estimate_date, e.created_at) = v_month)
    INTO v_n;
  RETURN v_n;
END
$function$;
REVOKE ALL ON FUNCTION public.shop_bill_usage(uuid, text) FROM PUBLIC, anon, authenticated;

-- ── logins ─────────────────────────────────────────────────────────────────
-- Does this row take a seat in its shop?
CREATE OR REPLACE FUNCTION public.user_takes_seat(p_tenant uuid, p_status text, p_deleted timestamptz, p_roles text[])
RETURNS boolean
LANGUAGE sql
IMMUTABLE
SET search_path TO 'public'
AS $function$
  -- Platform admin: the EXACT test is_global_admin() and the platform-admin
  -- guard use. 'global_admin' or ' GLOBAL_ADMIN' is not a platform admin
  -- anywhere, so it takes a seat. Status: only INACTIVE (whitespace removed,
  -- any case) frees a seat; nothing on the server stops any other status
  -- from working, so NULL, '', PENDING, look-alikes all count.
  SELECT p_tenant IS NOT NULL
     AND p_deleted IS NULL
     AND upper(regexp_replace(COALESCE(p_status, ''), '\s', '', 'g')) <> 'INACTIVE'
     AND NOT (COALESCE(p_roles, '{}'::text[]) @> ARRAY['GLOBAL_ADMIN']::text[]);
$function$;
REVOKE ALL ON FUNCTION public.user_takes_seat(uuid, text, timestamptz, text[]) FROM PUBLIC, anon, authenticated;

-- Active logins of a shop, leaving out one id (the row being written).
CREATE OR REPLACE FUNCTION public.shop_active_users(p_tenant uuid, p_except text DEFAULT NULL)
RETURNS integer
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path TO 'public'
AS $function$
  SELECT count(*)::int FROM public.users u
   WHERE u.tenant_id = p_tenant
     AND public.user_takes_seat(u.tenant_id, u.status, u.deleted_at, u.roles)
     AND (p_except IS NULL OR u.id <> p_except);
$function$;
REVOKE ALL ON FUNCTION public.shop_active_users(uuid, text) FROM PUBLIC, anon, authenticated;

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
-- Small and new: a plain index here locks nothing anyone is writing to.
CREATE INDEX IF NOT EXISTS idx_plan_limit_overages_tenant_month
  ON public.plan_limit_overages (tenant_id, bill_month);
ALTER TABLE public.plan_limit_overages ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS plan_limit_overages_read ON public.plan_limit_overages;
CREATE POLICY plan_limit_overages_read ON public.plan_limit_overages
  FOR SELECT TO authenticated
  USING (tenant_id = public.current_tenant_id() OR public.is_global_admin());
REVOKE ALL ON public.plan_limit_overages FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.plan_limit_overages TO authenticated;

-- Not shop data: the platform's record of what was accepted over a limit
-- (and, with 20270210, after a plan ended). Kept out of shop backups the way
-- shop_backup_records is (20261203): a backup never carries the flags, and a
-- restore -- which deletes and re-inserts only shop_backup_tables() -- can
-- never wipe them. A backup file made while it was still listed (DEV only,
-- between 20270207 and this change) restores fine: restore_stage returns 0
-- for a table it does not restore, and _backup_missing_tables only asks for
-- tables the database needs, so an extra one in the file is ignored.
-- Anchored on the live body, so whatever the list holds today is kept.
DO $p$
DECLARE
  v_src text;
  v_old text := E'\n  ]::text[]';
  v_new text := E', ''plan_limit_overages''\n  ]::text[]';
BEGIN
  SELECT prosrc INTO v_src FROM pg_proc
   WHERE proname = 'shop_backup_excluded' AND pronamespace = 'public'::regnamespace;
  IF position('''plan_limit_overages''' in v_src) > 0 THEN
    RETURN;  -- already excluded
  END IF;
  IF v_src IS NULL OR (length(v_src) - length(replace(v_src, v_old, ''))) / length(v_old) <> 1 THEN
    RAISE EXCEPTION 'anchor not found exactly once in shop_backup_excluded';
  END IF;
  EXECUTE format($f$CREATE OR REPLACE FUNCTION public.shop_backup_excluded()
RETURNS text[] LANGUAGE sql IMMUTABLE AS %L$f$, replace(v_src, v_old, v_new));
END $p$;

DO $chk$
BEGIN
  IF EXISTS (SELECT 1 FROM public.shop_backup_tables() WHERE table_name = 'plan_limit_overages') THEN
    RAISE EXCEPTION 'plan_limit_overages must not be part of a shop backup';
  END IF;
END $chk$;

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
  v_enforced boolean;
  v_used    integer;
  v_headers text;
  v_offline_marked boolean;
  v_online  boolean;
  v_reason  text;
BEGIN
  IF current_setting('app.restoring', true) = 'on' THEN
    RETURN NEW;
  END IF;

  IF TG_TABLE_NAME = 'sales' THEN
    v_kind := 'SALE';
    v_date := NEW.date;
    v_source := upper(COALESCE(NEW.source_app, 'WEB'));
  ELSIF TG_TABLE_NAME = 'invoices' THEN
    IF NEW.sale_id IS NOT NULL OR NEW.deleted_at IS NOT NULL THEN
      RETURN NEW;
    END IF;
    v_kind := 'INVOICE';
    v_date := NEW.invoice_date;
    v_source := CASE WHEN auth.uid() IS NULL THEN 'AUTOMATIC' ELSE 'INVOICE' END;
  ELSIF TG_TABLE_NAME = 'estimates' THEN
    IF NEW.doc_type IS DISTINCT FROM 'MANUAL_INVOICE' OR NEW.deleted_at IS NOT NULL THEN
      RETURN NEW;
    END IF;
    v_kind := 'INVOICE_ONLY';
    v_date := NEW.estimate_date;
    v_source := 'INVOICE_ONLY';
  ELSE
    RETURN NEW;
  END IF;

  SELECT l.plan, l.max_bills_month, l.enforced INTO v_plan, v_limit, v_enforced
    FROM public.plan_limits(public.limits_plan_of(NEW.tenant_id)) l;
  IF v_limit IS NULL OR NOT v_enforced THEN
    RETURN NEW;
  END IF;

  v_month := public.bill_month(v_date, NEW.created_at);

  PERFORM pg_advisory_xact_lock(hashtextextended('plan_bill_cap:' || NEW.tenant_id::text || ':' || v_month, 0));
  v_used := public.shop_bill_usage(NEW.tenant_id, v_month);
  IF v_used < v_limit THEN
    RETURN NEW;
  END IF;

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
    RAISE EXCEPTION 'PLAN_BILL_LIMIT: This shop has made % of its % bills for % on the % plan. Upgrade the plan to make more bills this month.',
      v_used, v_limit, to_char((v_month || '-01')::date, 'FMMonth YYYY'), initcap(v_plan)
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

-- ── the login guard ────────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public._plan_user_cap_guard()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  v_plan   text;
  v_max    integer;
  v_enforced boolean;
  v_active integer;
BEGIN
  IF current_setting('app.restoring', true) = 'on' THEN
    RETURN NEW;
  END IF;
  IF NOT public.user_takes_seat(NEW.tenant_id, NEW.status, NEW.deleted_at, NEW.roles) THEN
    RETURN NEW;
  END IF;
  IF TG_OP = 'UPDATE' THEN
    IF OLD.tenant_id IS NOT DISTINCT FROM NEW.tenant_id
       AND public.user_takes_seat(OLD.tenant_id, OLD.status, OLD.deleted_at, OLD.roles) THEN
      RETURN NEW;
    END IF;
  ELSIF EXISTS (SELECT 1 FROM public.users u WHERE u.id = NEW.id) THEN
    RETURN NEW;
  END IF;

  SELECT l.plan, l.max_users, l.enforced INTO v_plan, v_max, v_enforced
    FROM public.plan_limits(public.limits_plan_of(NEW.tenant_id)) l;
  IF v_max IS NULL OR NOT v_enforced THEN
    RETURN NEW;
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('plan_user_cap:' || NEW.tenant_id::text, 0));
  v_active := public.shop_active_users(NEW.tenant_id, NEW.id);
  IF v_active >= v_max THEN
    RAISE EXCEPTION 'PLAN_USER_LIMIT: The % plan allows % login%, and this shop has %. Upgrade the plan, or switch off a login first.',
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
-- One answer for every app: no client counts rows itself. On Free the limits
-- are returned for display with enforced = false, and no warning is raised.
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
  v_enforced boolean;
  v_month  text := to_char(now() AT TIME ZONE 'Asia/Kolkata', 'YYYY-MM');
  v_used   integer;
  v_active integer;
  v_over   integer;
BEGIN
  IF v_tenant IS NULL OR auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Access denied' USING ERRCODE = 'insufficient_privilege';
  END IF;
  SELECT l.plan, l.max_users, l.max_bills_month, l.enforced INTO v_plan, v_users_max, v_bills_max, v_enforced
    FROM public.plan_limits(public.limits_plan_of(v_tenant)) l;
  -- No bill limit: the count is not shown anywhere, so it is not made.
  v_used   := CASE WHEN v_bills_max IS NULL THEN NULL ELSE public.shop_bill_usage(v_tenant, v_month) END;
  v_active := public.shop_active_users(v_tenant, NULL);
  SELECT count(*)::int INTO v_over FROM public.plan_limit_overages o
   WHERE o.tenant_id = v_tenant AND o.bill_month = v_month;
  RETURN jsonb_build_object(
    'plan',          v_plan,
    'month',         v_month,
    'enforced',      v_enforced,
    'bills_used',    v_used,
    'bills_limit',   v_bills_max,
    -- Not enforced (Free): the limits are shown, but nothing is "left".
    'bills_left',    CASE WHEN v_bills_max IS NULL OR NOT v_enforced THEN NULL ELSE GREATEST(0, v_bills_max - v_used) END,
    'bills_pct',     CASE WHEN v_bills_max IS NULL OR NOT v_enforced THEN NULL ELSE LEAST(100, round(v_used * 100.0 / v_bills_max))::int END,
    'bills_warning', v_enforced AND v_bills_max IS NOT NULL AND v_used * 100 >= v_bills_max * 80,
    'bills_reached', v_enforced AND v_bills_max IS NOT NULL AND v_used >= v_bills_max,
    'bills_over_limit_accepted', v_over,
    'users_active',  v_active,
    'users_limit',   v_users_max,
    'users_left',    CASE WHEN v_users_max IS NULL OR NOT v_enforced THEN NULL ELSE GREATEST(0, v_users_max - v_active) END,
    'users_full',    v_enforced AND v_users_max IS NOT NULL AND v_active >= v_users_max);
END
$function$;
REVOKE ALL ON FUNCTION public.get_plan_usage() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_plan_usage() TO authenticated;

-- ── an unfinished login, by email (dynamic-service retry) ──────────────────
-- The auth user with this email (case-insensitive), or NULL. Only facts a
-- person cannot set on their own account: APP metadata (written by the
-- service role when dynamic-service made the login), whether it ever signed
-- in, and whether a profile row exists for it in ANY shop (soft-deleted
-- included). User metadata is never read: anyone can set it at sign-up.
-- age_seconds is the database's own clock (no edge/DB clock skew): a login
-- younger than 2 minutes may belong to a call still in flight (two "add
-- login" calls for the same email), so the retry must not touch it.
-- Service role only: it reads auth.users.
CREATE OR REPLACE FUNCTION public.auth_login_by_email(p_email text)
RETURNS jsonb
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path TO 'public'
AS $function$
  SELECT jsonb_build_object(
           'id', u.id,
           'pending_login_tenant', u.raw_app_meta_data->>'pending_login_tenant',
           'last_sign_in_at', u.last_sign_in_at,
           'has_profile', EXISTS (SELECT 1 FROM public.users p WHERE p.id = u.id::text),
           'age_seconds', floor(extract(epoch FROM (now() - u.created_at)))::bigint)
    FROM auth.users u
   WHERE lower(u.email) = lower(btrim(p_email))
   ORDER BY u.created_at DESC
   LIMIT 1;
$function$;
REVOKE ALL ON FUNCTION public.auth_login_by_email(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.auth_login_by_email(text) TO service_role;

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
  v_enforced boolean;
  v_active integer;
BEGIN
  SELECT l.plan, l.max_users, l.enforced INTO v_plan, v_max, v_enforced
    FROM public.plan_limits(public.limits_plan_of(p_tenant)) l;
  v_active := public.shop_active_users(p_tenant, NULL);
  RETURN jsonb_build_object('plan', v_plan, 'users_active', v_active, 'users_limit', v_max,
                            'full', v_enforced AND v_max IS NOT NULL AND v_active >= v_max);
END
$function$;
REVOKE ALL ON FUNCTION public.plan_seat_status(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.plan_seat_status(uuid) TO service_role;

COMMIT;
