-- ==============================================================
-- UNDO of 20270207_plan_limits_server (plan limits on the server)
-- ==============================================================
-- Removes everything 20270207 added and puts get_my_effective_plan back to
-- its 20270181 body. Nothing in the shop data is changed or lost, apart from
-- the plan_limit_overages table (the record of bills accepted over a limit).
-- Take a fresh backup first (gh workflow run db-backup.yml).
--
-- Fastest way to STOP enforcement, without removing anything: run only the
-- four DROP TRIGGER lines of PART 2.
--
-- If 20270210 (plan-ended lock) is installed, undo it first: it uses these
-- functions and the overages table.
--
-- PART 1, OUTSIDE a transaction, one statement at a time. The three odd-date
-- indexes MUST go before _bill_date_odd() is dropped (they are built on it).
-- The three range indexes are harmless to keep; drop them only if wanted.
--   DROP INDEX CONCURRENTLY IF EXISTS public.idx_sales_tenant_odd_bill_date;
--   DROP INDEX CONCURRENTLY IF EXISTS public.idx_invoices_tenant_unpaired_odd_date;
--   DROP INDEX CONCURRENTLY IF EXISTS public.idx_estimates_tenant_invoice_only_odd_date;
--   -- optional:
--   DROP INDEX CONCURRENTLY IF EXISTS public.idx_sales_tenant_bill_date;
--   DROP INDEX CONCURRENTLY IF EXISTS public.idx_invoices_tenant_unpaired_date;
--   DROP INDEX CONCURRENTLY IF EXISTS public.idx_estimates_tenant_invoice_only_date;
--
-- PART 2, one transaction (below).

BEGIN;
SET LOCAL lock_timeout = '10s';

-- stop enforcement
DROP TRIGGER IF EXISTS trg_zz_plan_bill_cap ON public.sales;
DROP TRIGGER IF EXISTS trg_zz_plan_bill_cap ON public.invoices;
DROP TRIGGER IF EXISTS trg_zz_plan_bill_cap ON public.estimates;
DROP TRIGGER IF EXISTS trg_zz_plan_user_cap ON public.users;

-- get_my_effective_plan as 20270181 left it (it no longer calls effective_plan_of)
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

-- the functions 20270207 added (callers first)
DROP FUNCTION IF EXISTS public._plan_bill_cap_guard();
DROP FUNCTION IF EXISTS public._plan_user_cap_guard();
DROP FUNCTION IF EXISTS public.get_plan_usage();
DROP FUNCTION IF EXISTS public.plan_seat_status(uuid);
DROP FUNCTION IF EXISTS public.auth_login_by_email(text);
DROP FUNCTION IF EXISTS public.shop_bill_usage(uuid, text);
DROP FUNCTION IF EXISTS public._bill_date_odd(text);   -- fails if an odd-date index is still there: run PART 1
DROP FUNCTION IF EXISTS public.bill_month(text, timestamptz);
DROP FUNCTION IF EXISTS public.shop_active_users(uuid, text);
DROP FUNCTION IF EXISTS public.user_takes_seat(uuid, text, timestamptz, text[]);
DROP FUNCTION IF EXISTS public.plan_limits(text);
DROP FUNCTION IF EXISTS public.limits_plan_of(uuid);
DROP FUNCTION IF EXISTS public.effective_plan_of(uuid);
DROP FUNCTION IF EXISTS public._effective_plan_core(uuid, boolean);

-- Take it back out of shop_backup_excluded() (added by 20270207), keeping the rest.
DO $p$
DECLARE v_src text;
BEGIN
  SELECT prosrc INTO v_src FROM pg_proc
   WHERE proname = 'shop_backup_excluded' AND pronamespace = 'public'::regnamespace;
  IF position(', ''plan_limit_overages''' in v_src) > 0 THEN
    EXECUTE format($f$CREATE OR REPLACE FUNCTION public.shop_backup_excluded()
RETURNS text[] LANGUAGE sql IMMUTABLE AS %L$f$, replace(v_src, ', ''plan_limit_overages''', ''));
  END IF;
END $p$;
DROP TABLE IF EXISTS public.plan_limit_overages;

DELETE FROM supabase_migrations.schema_migrations WHERE name = '20270207_plan_limits_server';

COMMIT;

-- Then redeploy dynamic-service from main (the previous version), and the
-- web/phone builds from before this PR if they are already out.
