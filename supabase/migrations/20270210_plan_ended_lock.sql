-- "Plan ended" lock (owner's ask, Director decisions 17 Dec 2026).
--
-- When a shop's trial or paid period has ended (past its grace) and no new
-- plan is active, the shop stays fully open for LOOKING (reads, print, share,
-- PDF, export, reports, backup download, sign-in, plan + payment screens,
-- support) and for COLLECTING money owed (client receipts, supplier
-- payments). Making or changing an entry is locked: bills, invoices,
-- estimates, purchases, expenses, products, stock moves, customers,
-- suppliers, bill edits / voids / returns, payroll, orders, van routes,
-- adding logins.
--
-- BEHIND A SWITCH, OFF BY DEFAULT. With `_platform_switches.plan_ended_lock`
-- off (or absent) every function below behaves exactly as before this
-- migration. Turn it on with:
--   UPDATE public._platform_switches SET enabled = true, updated_at = now()
--    WHERE key = 'plan_ended_lock';
-- Exempt a shop (the owner's own shops, the demo shop) with:
--   INSERT INTO public._plan_lock_exempt (tenant_id, reason) VALUES ('<id>', '<why>');
--
-- THE STATE is computed at read time from the tenant row, in ONE function,
-- plan_state_of(), with the same thresholds as get_my_effective_plan:
--   trial  ended  = now() > greatest(trial_end_date, 2026-08-20) + 7 days
--   paid   ended  = now() >= plan_paid_until + billing_grace_days()
-- In between (past the end, inside the grace) the state is GRACE: not locked.
-- Paying (grant_paid_plan) moves plan_paid_until forward and the lock is gone
-- on the next read; nothing is stored.
--
-- WHO IS NEVER LOCKED: the service role (edge functions: billing, payment,
-- login creation, which checks plan_seat_status itself), anything not sent
-- through the Data API (cron, SQL, internal jobs), a shop restore
-- (app.restoring = on), a platform admin, an exempt shop.
--
-- HOW A WRITE IS DECIDED. A BEFORE trigger on every entry table reads the
-- request PostgREST is serving (request.path):
--   * an RPC on the open list (collections, supplier payments, balance
--     upkeep, e-invoice of an existing invoice): allowed;
--   * a direct write to an entry table, or any other RPC that writes one:
--     locked.
-- A locked write is REFUSED only when it is proven to be made live, while the
-- user waits: the request carries x-bill-online: 1 or x-live-write: 1, or it is
-- a till bill sent online, an appointment completion, "Invoice only", or a
-- signed-in invoice insert. OFFLINE WORK IS NEVER REFUSED: everything else
-- (queued replays, till offline bills and batches, and calls the server cannot
-- tell apart from a replay) is accepted and written to plan_limit_overages
-- with reason PLAN_ENDED, so the owner sees it.
-- Adding or re-activating a login in a locked shop is always refused (logins
-- are never made offline).
--
-- Refusal: 'PLAN_ENDED: ...', SQLSTATE 23514, support code PLAN-03.
--
-- Feature gates: with the switch ON, get_my_effective_plan for a LOCKED shop
-- answers the plan the shop was using when it ended (so every screen it had
-- stays visible, read-only) instead of FREE. Switch off: unchanged.

-- Adding triggers takes a short lock on each entry table. Fail fast (and
-- retry) rather than queue every sale behind a waiting lock.
SET LOCAL lock_timeout = '10s';

-- ── the switch and the exemptions ──────────────────────────────────────────
-- Leading "_": not a shop table, so shop backup and restore leave them alone.
CREATE TABLE IF NOT EXISTS public._platform_switches (
  key        text PRIMARY KEY,
  enabled    boolean NOT NULL DEFAULT false,
  note       text,
  updated_at timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE public._platform_switches ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public._platform_switches FROM PUBLIC, anon, authenticated;
INSERT INTO public._platform_switches (key, enabled, note)
VALUES ('plan_ended_lock', false, 'Lock new entries in shops whose plan has ended (20270210)')
ON CONFLICT (key) DO NOTHING;

CREATE TABLE IF NOT EXISTS public._plan_lock_exempt (
  tenant_id  uuid PRIMARY KEY REFERENCES public.tenants(id) ON DELETE CASCADE,
  reason     text,
  created_at timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE public._plan_lock_exempt ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public._plan_lock_exempt FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.plan_lock_switch_on()
RETURNS boolean
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path TO 'public'
AS $function$
  SELECT COALESCE((SELECT s.enabled FROM public._platform_switches s WHERE s.key = 'plan_ended_lock'), false);
$function$;
REVOKE ALL ON FUNCTION public.plan_lock_switch_on() FROM PUBLIC, anon, authenticated;

-- ── the state ──────────────────────────────────────────────────────────────
-- { state: ACTIVE | GRACE | ENDED, kind: TRIAL | PAID | OTHER, ends_at, ended_on,
--   last_plan (what to offer on renew), view_plan (what the shop was using) }
CREATE OR REPLACE FUNCTION public.plan_state_of(p_tenant uuid)
RETURNS jsonb
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path TO 'public'
AS $function$
  WITH t AS (
    SELECT plan, status, trial_end_date, plan_paid_until, plan_after_period
      FROM public.tenants WHERE id = p_tenant LIMIT 1
  ), k AS (
    SELECT t.*,
           CASE WHEN upper(btrim(coalesce(t.plan, ''))) = 'STARTER' THEN 'GROWTH'
                WHEN upper(btrim(coalesce(t.plan, ''))) IN ('FREE','GROWTH','PRO','ENTERPRISE')
                  THEN upper(btrim(t.plan)) ELSE 'FREE' END AS known,
           (t.status IS DISTINCT FROM 'TRIAL' AND t.plan_paid_until IS NOT NULL) AS paid,
           (t.status = 'TRIAL' AND t.trial_end_date IS NOT NULL) AS trial
      FROM t
  ), e AS (
    SELECT k.*,
           CASE WHEN k.paid THEN k.plan_paid_until + make_interval(days => public.billing_grace_days())
                WHEN k.trial THEN greatest(k.trial_end_date, timestamptz '2026-08-20T00:00:00Z') + interval '7 days'
           END AS ends_at
      FROM k
  )
  SELECT COALESCE((
    SELECT jsonb_build_object(
      'state', CASE
        WHEN e.paid AND now() >= e.ends_at THEN 'ENDED'
        WHEN e.paid AND e.plan_after_period IS NULL AND now() >= e.plan_paid_until THEN 'GRACE'
        WHEN e.paid THEN 'ACTIVE'
        WHEN e.trial AND now() > e.ends_at THEN 'ENDED'
        WHEN e.trial AND now() > e.trial_end_date THEN 'GRACE'
        ELSE 'ACTIVE' END,
      'kind', CASE WHEN e.paid THEN 'PAID' WHEN e.trial THEN 'TRIAL' ELSE 'OTHER' END,
      'ends_at', e.ends_at,
      -- the day the plan itself ended (before the grace), for "Your plan
      -- ended on 14 Dec": apps show it, they do not work it out
      'ended_on', CASE WHEN e.paid THEN e.plan_paid_until
                       WHEN e.trial THEN greatest(e.trial_end_date, timestamptz '2026-08-20T00:00:00Z') END,
      'last_plan', CASE WHEN e.known = 'FREE' THEN 'GROWTH' ELSE e.known END,
      'view_plan', CASE
        WHEN e.trial AND public.plan_rank('PRO') > public.plan_rank(e.known) THEN 'PRO'
        ELSE e.known END)
      FROM e), jsonb_build_object('state', 'ACTIVE', 'kind', 'OTHER'));
$function$;
REVOKE ALL ON FUNCTION public.plan_state_of(uuid) FROM PUBLIC, anon, authenticated;

-- The one answer every guard asks: is this shop locked right now?
CREATE OR REPLACE FUNCTION public.shop_plan_locked(p_tenant uuid)
RETURNS boolean
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path TO 'public'
AS $function$
  SELECT p_tenant IS NOT NULL
     AND public.plan_lock_switch_on()
     AND NOT EXISTS (SELECT 1 FROM public._plan_lock_exempt x WHERE x.tenant_id = p_tenant)
     AND public.plan_state_of(p_tenant)->>'state' = 'ENDED';
$function$;
REVOKE ALL ON FUNCTION public.shop_plan_locked(uuid) FROM PUBLIC, anon, authenticated;

-- ── feature gates (get_my_effective_plan) ──────────────────────────────────
-- Switch off: exactly 20270207. Switch on and locked: the plan in use when
-- the shop ended (screens stay visible; writes are locked below).
CREATE OR REPLACE FUNCTION public.effective_plan_of(p_tenant uuid)
RETURNS text
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path TO 'public'
AS $function$
  SELECT CASE WHEN public.shop_plan_locked(p_tenant)
              THEN public.plan_state_of(p_tenant)->>'view_plan'
              ELSE public._effective_plan_core(p_tenant, false) END;
$function$;
REVOKE ALL ON FUNCTION public.effective_plan_of(uuid) FROM PUBLIC, anon, authenticated;

-- ── flags: entries accepted after the end ──────────────────────────────────
ALTER TABLE public.plan_limit_overages DROP CONSTRAINT IF EXISTS plan_limit_overages_doc_kind_check;
ALTER TABLE public.plan_limit_overages ADD CONSTRAINT plan_limit_overages_doc_kind_check
  CHECK (doc_kind IN ('SALE', 'INVOICE', 'INVOICE_ONLY', 'ENTRY'));

-- ── which request is open ──────────────────────────────────────────────────
-- request.path is 'rpc/<name>' or '<table>' (with or without a leading '/').
-- Collections and supplier payments stay open: a shop must be able to collect
-- what it is owed. Balance upkeep and the e-invoice of an EXISTING invoice
-- make no new entry.
CREATE OR REPLACE FUNCTION public.plan_lock_open_rpc(p_name text)
RETURNS boolean
LANGUAGE sql
IMMUTABLE
SET search_path TO 'public'
AS $function$
  SELECT p_name = ANY (ARRAY[
    'settle_client_payment', 'settle_sale_payment', 'edit_client_payment', 'delete_client_payment',
    'settle_supplier_payment', 'settle_purchase_payment', 'edit_supplier_payment', 'delete_supplier_payment',
    'offset_supplier_credit_note', 'reconcile_purchase_money', 'resync_purchase_batch',
    'sync_client_outstanding_balance', 'recompute_client_outstanding',
    'enqueue_irn_request', 'claim_payment_reminder', 'settle_payment_reminder'
  ]::text[]);
$function$;
REVOKE ALL ON FUNCTION public.plan_lock_open_rpc(text) FROM PUBLIC, anon, authenticated;

-- ── the guard ──────────────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public._plan_lock_guard()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  v_row     jsonb;
  v_tenant  uuid;
  v_path    text;
  v_rpc     text;
  v_headers json;
  v_offline boolean;
  v_live    boolean;
  v_flag    boolean;
  v_state   jsonb;
BEGIN
  -- Fast path first: the switch is off on every shop until the owner says go.
  IF NOT public.plan_lock_switch_on() THEN
    RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
  END IF;
  IF current_setting('app.restoring', true) = 'on' THEN
    RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
  END IF;
  -- Not a Data API request (cron, SQL, internal jobs), or the service role.
  v_path := ltrim(COALESCE(current_setting('request.path', true), ''), '/');
  IF v_path = '' OR COALESCE(auth.role(), '') = 'service_role' THEN
    RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
  END IF;

  v_row := CASE WHEN TG_OP = 'DELETE' THEN to_jsonb(OLD) ELSE to_jsonb(NEW) END;
  v_tenant := NULLIF(v_row->>'tenant_id', '')::uuid;
  IF NOT public.shop_plan_locked(v_tenant) OR public.is_global_admin() THEN
    RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
  END IF;

  v_rpc := CASE WHEN v_path LIKE 'rpc/%' THEN substr(v_path, 5) END;
  IF v_rpc IS NOT NULL AND public.plan_lock_open_rpc(v_rpc) THEN
    RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
  END IF;
  -- A direct write to a table that is not an entry table (client_payments,
  -- settings, ...) reaches an entry table only through its own triggers.
  IF v_rpc IS NULL AND v_path IS DISTINCT FROM TG_TABLE_NAME
     AND v_path NOT IN ('sales','sales_returns','invoices','estimates','purchases','purchase_returns',
                        'purchase_orders','expenses','products','clients','suppliers','stock_transfers',
                        'movement_log','payroll','orders','sale_orders','routes','route_stops',
                        'staff_advances','production_orders','delivery_challans','van_trip_stock_log','users') THEN
    RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
  END IF;

  v_state := public.plan_state_of(v_tenant);

  -- Logins: refuse only a change that takes a seat (new, re-activated,
  -- un-deleted, moved in, or no longer a platform admin). Never offline.
  IF TG_TABLE_NAME = 'users' THEN
    IF TG_OP = 'DELETE'
       OR NOT public.user_takes_seat(NEW.tenant_id, NEW.status, NEW.deleted_at, NEW.roles)
       OR (TG_OP = 'UPDATE' AND OLD.tenant_id IS NOT DISTINCT FROM NEW.tenant_id
           AND public.user_takes_seat(OLD.tenant_id, OLD.status, OLD.deleted_at, OLD.roles))
       OR (TG_OP = 'INSERT' AND EXISTS (SELECT 1 FROM public.users u WHERE u.id = NEW.id)) THEN
      RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
    END IF;
    RAISE EXCEPTION 'PLAN_ENDED: This shop''s plan has ended, so no login can be added. Renew the plan to add logins.'
      USING ERRCODE = 'check_violation',
            DETAIL  = json_build_object('code', 'PLAN-03', 'state', v_state)::text,
            HINT    = 'PLAN-03';
  END IF;

  -- Proven live, or not?
  v_offline := COALESCE(current_setting('app.till_receive', true) = 'on', false)
            OR COALESCE(NULLIF(current_setting('app.till_offline_accept', true), '') IS NOT NULL, false);
  BEGIN
    v_headers := NULLIF(current_setting('request.headers', true), '')::json;
  EXCEPTION WHEN others THEN
    v_headers := NULL;
  END;
  v_live := NOT v_offline AND COALESCE(
       v_headers->>'x-bill-online' = '1'
    OR v_headers->>'x-live-write' = '1'
    OR v_rpc IN ('till_process_sale', 'complete_appointment', 'create_invoice_only')
    OR (v_rpc IS NULL AND v_path = 'invoices' AND TG_TABLE_NAME = 'invoices' AND TG_OP = 'INSERT'), false);

  IF v_live THEN
    RAISE EXCEPTION 'PLAN_ENDED: This shop''s plan has ended. Renew the plan to make new entries; everything already saved can still be viewed, printed and shared.'
      USING ERRCODE = 'check_violation',
            DETAIL  = json_build_object('code', 'PLAN-03', 'state', v_state)::text,
            HINT    = 'PLAN-03';
  END IF;

  -- Accepted: flag the entry itself (not the ledger, stock and item rows a
  -- bill writes along the way).
  v_flag := pg_trigger_depth() = 1 AND (
       TG_TABLE_NAME IN ('sales','sales_returns','estimates','purchases','purchase_returns','purchase_orders',
                         'expenses','stock_transfers','payroll','orders','sale_orders','routes',
                         'staff_advances','production_orders','delivery_challans')
    OR (TG_TABLE_NAME = 'invoices' AND (v_row->>'sale_id') IS NULL)
    OR (TG_TABLE_NAME IN ('products','clients','suppliers') AND (TG_OP = 'INSERT' OR v_path = TG_TABLE_NAME))
    OR (TG_TABLE_NAME = 'movement_log' AND v_rpc IN ('adjust_inventory_atomic','transfer_inventory_atomic','write_off_batch')));
  IF v_flag THEN
    INSERT INTO public.plan_limit_overages
      (tenant_id, doc_kind, doc_id, bill_month, used_before, bill_limit, plan, source_app, reason)
    -- One flag per entry per transaction: a bill's own follow-up UPDATE in
    -- the same RPC is the same action. source_app = first operation + request.
    VALUES (v_tenant, 'ENTRY', TG_TABLE_NAME || ':' || COALESCE(v_row->>'id', '?') || ':' || txid_current(),
            to_char(now() AT TIME ZONE 'Asia/Kolkata', 'YYYY-MM'), 0, 0,
            COALESCE(v_state->>'last_plan', 'FREE'), left(TG_OP || ' ' || v_path, 120), 'PLAN_ENDED')
    ON CONFLICT (doc_kind, doc_id) DO NOTHING;
  END IF;

  RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
END
$function$;
REVOKE ALL ON FUNCTION public._plan_lock_guard() FROM PUBLIC, anon, authenticated;

-- "zy": runs before the bill cap guard (trg_zz_plan_bill_cap) and the login
-- cap guard, so a locked shop gets the "plan ended" answer, not a limit.
DO $do$
DECLARE
  v_tbl text;
BEGIN
  FOREACH v_tbl IN ARRAY ARRAY[
    'sales','sales_returns','invoices','estimates','purchases','purchase_returns','purchase_orders',
    'expenses','products','clients','suppliers','stock_transfers','movement_log','payroll','orders',
    'sale_orders','routes','route_stops','staff_advances','production_orders','delivery_challans',
    'van_trip_stock_log','users']
  LOOP
    IF to_regclass('public.' || v_tbl) IS NULL THEN
      RAISE EXCEPTION 'plan lock: table public.% is missing', v_tbl;
    END IF;
    EXECUTE format('DROP TRIGGER IF EXISTS trg_zy_plan_lock ON public.%I', v_tbl);
    EXECUTE format('CREATE TRIGGER trg_zy_plan_lock BEFORE INSERT OR UPDATE OR DELETE ON public.%I
                    FOR EACH ROW EXECUTE FUNCTION public._plan_lock_guard()', v_tbl);
  END LOOP;
END
$do$;

-- ── what the apps read ─────────────────────────────────────────────────────
-- Same signature and fields as 20270207 (with its fixes A-E); adds the lock
-- fields. bills_over_limit_accepted counts only the bill limit's own flags
-- (no PLAN_ENDED flag exists while the switch is off, so the same number).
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
  v_after  integer;
  v_state  jsonb;
  v_locked boolean;
BEGIN
  IF v_tenant IS NULL OR auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Access denied' USING ERRCODE = 'insufficient_privilege';
  END IF;
  SELECT l.plan, l.max_users, l.max_bills_month, l.enforced INTO v_plan, v_users_max, v_bills_max, v_enforced
    FROM public.plan_limits(public.limits_plan_of(v_tenant)) l;
  -- No bill limit: the count is not shown anywhere, so it is not made.
  v_used   := CASE WHEN v_bills_max IS NULL THEN NULL ELSE public.shop_bill_usage(v_tenant, v_month) END;
  v_active := public.shop_active_users(v_tenant, NULL);
  SELECT count(*) FILTER (WHERE o.reason <> 'PLAN_ENDED' AND o.bill_month = v_month)::int,
         count(*) FILTER (WHERE o.reason = 'PLAN_ENDED')::int
    INTO v_over, v_after
    FROM public.plan_limit_overages o
   WHERE o.tenant_id = v_tenant;
  v_state  := public.plan_state_of(v_tenant);
  v_locked := public.shop_plan_locked(v_tenant);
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
    'users_full',    v_enforced AND v_users_max IS NOT NULL AND v_active >= v_users_max,
    'plan_state',    v_state->>'state',
    'plan_kind',     v_state->>'kind',
    'plan_ends_at',  v_state->'ends_at',
    'plan_ended_on', v_state->'ended_on',
    'last_plan',     v_state->>'last_plan',
    'locked',        v_locked,
    'entries_after_end', v_after);
END
$function$;
REVOKE ALL ON FUNCTION public.get_plan_usage() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_plan_usage() TO authenticated;

-- dynamic-service (service role) asks this before making a login; it adds
-- `locked` so a locked shop gets PLAN-03 there too.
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
                            'full', v_enforced AND v_max IS NOT NULL AND v_active >= v_max,
                            'locked', public.shop_plan_locked(p_tenant));
END
$function$;
REVOKE ALL ON FUNCTION public.plan_seat_status(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.plan_seat_status(uuid) TO service_role;
