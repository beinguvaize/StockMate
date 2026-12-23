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
-- through the Data API (SQL, internal jobs; the recurring-invoice cron skips
-- locked shops itself), a shop restore (app.restoring = on), a platform admin,
-- an exempt shop. Never-paid FREE shops are not locked unless the second
-- switch plan_ended_lock_includes_free is on (owner decision still open).
--
-- HOW A WRITE IS DECIDED: by the row being written and the session, not by
-- the URL (see _plan_lock_guard below). A BEFORE trigger sits on every shop
-- table through which business enters (ENTRY) and every table normally
-- written only as a consequence (DERIVED: stock, ledger, lines). A row
-- written by another row's trigger follows that row's decision. Open RPCs
-- (collections, supplier payments, balance upkeep, the IRN of an existing
-- invoice) are recognised by a marker the function itself sets.
--
-- A locked write is REFUSED only when it is proven to be made live, while the
-- user waits: the request carries x-bill-online or x-live-write = 1 (or true),
-- or it is a till bill sent online, an appointment completion, "Invoice
-- only", or a signed-in invoice POST. OFFLINE AND UNMARKED WORK IS NEVER
-- REFUSED: everything else is accepted and written to plan_limit_overages
-- (ENTRY / PLAN_ENDED, at most once per entry per day) so the owner sees it.
-- THIS IS NOT A HARD BLOCK FOR EVERY CLIENT: the shipped web POS sends no live
-- header, so its bills are accepted and flagged; the web stops a locked
-- action at the button instead.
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
BEGIN;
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
VALUES ('plan_ended_lock', false, 'Lock new entries in shops whose plan has ended (20270210)'),
       ('plan_ended_lock_includes_free', false,
        'Also lock never-paid FREE shops (status not TRIAL, no paid period). Owner decision still open (20270210)')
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
-- { state: ACTIVE | GRACE | ENDED, kind: TRIAL | PAID | FREE | OTHER, ends_at,
--   ended_on, last_plan (what to offer on renew), view_plan (what the shop was
--   using) }
--
-- Every tenant row resolves deliberately (status and plan compared trimmed and
-- upper-cased):
--   status TRIAL, plan_paid_until in the future: paid rule (ACTIVE, kind
--                                            PAID: never lock a paying shop)
--   status TRIAL, trial_end_date set ...... trial rule (ENDED 7 days after
--                                            greatest(trial_end, 2026-08-20))
--   status TRIAL, trial_end_date NULL ..... ACTIVE, kind TRIAL   (fail open)
--   any other status, plan_paid_until set . paid rule (ENDED at paid_until +
--                                            billing_grace_days())
--   any other status (ACTIVE, SUSPENDED, unknown strings), no paid period:
--     plan FREE (or unknown) ................ ACTIVE, kind FREE, unless the
--                                            second switch
--                                            plan_ended_lock_includes_free is
--                                            on: then ENDED, kind FREE
--     plan GROWTH / PRO / ENTERPRISE ........ ACTIVE, kind OTHER (fail open:
--                                            a granted plan with no paid
--                                            period, as get_my_effective_plan
--                                            treats it)
--   no tenant row ......................... ACTIVE, kind OTHER (fail open)
CREATE OR REPLACE FUNCTION public.plan_state_of(p_tenant uuid)
RETURNS jsonb
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path TO 'public'
AS $function$
  WITH t AS (
    SELECT plan, upper(btrim(coalesce(status, ''))) AS st, trial_end_date, plan_paid_until, plan_after_period
      FROM public.tenants WHERE id = p_tenant LIMIT 1
  ), k AS (
    SELECT t.*,
           CASE WHEN upper(btrim(coalesce(t.plan, ''))) = 'STARTER' THEN 'GROWTH'
                WHEN upper(btrim(coalesce(t.plan, ''))) IN ('FREE','GROWTH','PRO','ENTERPRISE')
                  THEN upper(btrim(t.plan)) ELSE 'FREE' END AS known,
           -- TRIAL with a paid period still running is a paying customer:
           -- the paid rule, never the trial rule (Tester N5c)
           (t.plan_paid_until IS NOT NULL AND (t.st <> 'TRIAL' OR t.plan_paid_until > now())) AS paid,
           (t.st = 'TRIAL' AND t.trial_end_date IS NOT NULL
            AND NOT (t.plan_paid_until IS NOT NULL AND t.plan_paid_until > now())) AS trial
      FROM t
  ), e AS (
    SELECT k.*,
           (NOT k.paid AND k.st <> 'TRIAL' AND k.known = 'FREE') AS free,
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
        WHEN e.free AND COALESCE((SELECT s.enabled FROM public._platform_switches s
                                   WHERE s.key = 'plan_ended_lock_includes_free'), false) THEN 'ENDED'
        ELSE 'ACTIVE' END,
      'kind', CASE WHEN e.paid THEN 'PAID' WHEN e.st = 'TRIAL' THEN 'TRIAL' WHEN e.free THEN 'FREE' ELSE 'OTHER' END,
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
  CHECK (doc_kind IN ('SALE', 'INVOICE', 'INVOICE_ONLY', 'ENTRY', 'SKIPPED'));

-- ── which RPC is open ──────────────────────────────────────────────────────
-- Collections and supplier payments stay open: a shop must be able to collect
-- what it is owed. Balance upkeep and the e-invoice of an EXISTING invoice
-- make no new entry. resync_purchase_batch is NOT open: it writes stock, so
-- after a (flagged) purchase edit its stock rows are flagged too.
--
-- An RPC is open only when BOTH hold:
--   * the function itself has run and said so: its first statement sets the
--     transaction-local marker app.plan_lock_open to its own name (added
--     below, into the live body, the way 20270208 adds its caller check);
--   * PostgREST is serving exactly that RPC (request.path = rpc/<name>).
-- So an open function called from inside a locked one (process_sale calling
-- a balance helper) opens nothing, and no client can set the marker.
CREATE OR REPLACE FUNCTION public.plan_lock_open_rpc(p_name text)
RETURNS boolean
LANGUAGE sql
IMMUTABLE
SET search_path TO 'public'
AS $function$
  SELECT p_name = ANY (ARRAY[
    'settle_client_payment', 'settle_sale_payment', 'edit_client_payment', 'delete_client_payment',
    'settle_supplier_payment', 'settle_purchase_payment', 'edit_supplier_payment', 'delete_supplier_payment',
    'offset_supplier_credit_note', 'reconcile_purchase_money',
    'sync_client_outstanding_balance', 'recompute_client_outstanding',
    'enqueue_irn_request', 'claim_payment_reminder', 'settle_payment_reminder'
  ]::text[]);
$function$;
REVOKE ALL ON FUNCTION public.plan_lock_open_rpc(text) FROM PUBLIC, anon, authenticated;

-- The marker, inserted as the first statement of each open RPC's live body.
-- Only this one line is added; the rest of every body is kept exactly (they
-- may carry the 20270208/09 caller checks). A function that is missing is
-- skipped and named; one whose body does not start the expected way stops
-- the migration.
DO $mk$
DECLARE
  r      record;
  v_def  text;
  v_src  text;
  v_new  text;
  v_pos  int;
  v_line text;
  v_old  text;
  v_skip text[] := ARRAY[]::text[];
BEGIN
  FOR r IN
    SELECT p.oid, p.proname, p.prosrc
      FROM pg_proc p JOIN pg_language l ON l.oid = p.prolang
     WHERE p.pronamespace = 'public'::regnamespace AND l.lanname = 'plpgsql'
       AND public.plan_lock_open_rpc(p.proname)
  LOOP
    -- Set only when empty: the OUTERMOST open RPC names the request, so an
    -- open RPC calling another (edit_supplier_payment -> settle_supplier_
    -- payment) stays open (Tester N3).
    v_line := format(E'\n  IF COALESCE(current_setting(''app.plan_lock_open'', true), '''') = '''' THEN PERFORM set_config(''app.plan_lock_open'', %L, true); END IF;  -- plan lock: open RPC (20270210)', r.proname);
    -- The earlier, always-set form of the marker (an older run of this file):
    -- upgraded in place to the set-only-when-empty form above, nothing else
    -- in the body changes. The undo removes either form exactly.
    v_old  := format(E'\n  PERFORM set_config(''app.plan_lock_open'', %L, true);  -- plan lock: open RPC (20270210)', r.proname);
    IF position(v_line in r.prosrc) > 0 THEN
      CONTINUE;  -- already marked, current form
    END IF;
    IF position(v_old in r.prosrc) > 0 THEN
      IF (length(r.prosrc) - length(replace(r.prosrc, v_old, ''))) / length(v_old) <> 1 THEN
        RAISE EXCEPTION 'plan lock: old marker of % found more than once', r.proname;
      END IF;
      v_src := r.prosrc;
      v_new := replace(v_src, v_old, v_line);
      v_def := pg_get_functiondef(r.oid);
      IF (length(v_def) - length(replace(v_def, v_src, ''))) / length(v_src) <> 1 THEN
        RAISE EXCEPTION 'plan lock: body of % not found exactly once in its definition', r.proname;
      END IF;
      EXECUTE replace(v_def, v_src, v_new);
      CONTINUE;
    END IF;
    IF position('app.plan_lock_open' in r.prosrc) > 0 THEN
      RAISE EXCEPTION 'plan lock: % mentions app.plan_lock_open in an unknown form; not changed', r.proname;
    END IF;
    -- the first BEGIN keyword of the body (after an optional DECLARE section)
    v_pos := (SELECT m.pos FROM (
                SELECT (regexp_instr(r.prosrc, '\mbegin\M', 1, 1, 1, 'i')) AS pos) m);
    IF v_pos IS NULL OR v_pos = 0
       OR regexp_replace(left(r.prosrc, v_pos - 1), '\s', '', 'g') !~* '^(--[^\n]*)*(declare.*)?begin$' THEN
      RAISE EXCEPTION 'plan lock: cannot place the open marker in %.%', 'public', r.proname;
    END IF;
    v_src := r.prosrc;
    v_new := left(v_src, v_pos - 1) || v_line || substr(v_src, v_pos);
    v_def := pg_get_functiondef(r.oid);
    IF (length(v_def) - length(replace(v_def, v_src, ''))) / length(v_src) <> 1 THEN
      RAISE EXCEPTION 'plan lock: body of % not found exactly once in its definition', r.proname;
    END IF;
    EXECUTE replace(v_def, v_src, v_new);
  END LOOP;
  SELECT array_agg(n) INTO v_skip FROM unnest(ARRAY[
    'settle_client_payment', 'settle_sale_payment', 'edit_client_payment', 'delete_client_payment',
    'settle_supplier_payment', 'settle_purchase_payment', 'edit_supplier_payment', 'delete_supplier_payment',
    'offset_supplier_credit_note', 'reconcile_purchase_money',
    'sync_client_outstanding_balance', 'recompute_client_outstanding',
    'enqueue_irn_request', 'claim_payment_reminder', 'settle_payment_reminder']) n
   WHERE NOT EXISTS (SELECT 1 FROM pg_proc p WHERE p.pronamespace = 'public'::regnamespace AND p.proname = n
                       AND position('app.plan_lock_open' in p.prosrc) > 0);
  IF v_skip IS NOT NULL THEN
    RAISE NOTICE 'plan lock: open RPCs not found (nothing to mark): %', v_skip;
  END IF;
END
$mk$;

-- Invoices: e-way bill, transport, IRN and delivery progress of an EXISTING
-- invoice, and collecting on it (paid amount / payment status, any status
-- but a cancel). Estimates: Mark sent / accepted / rejected. Nothing else
-- changes in such an update, so it is paperwork, not a new entry.
CREATE OR REPLACE FUNCTION public._plan_lock_paperwork_only(p_table text, p_old jsonb, p_new jsonb)
RETURNS boolean
LANGUAGE sql
IMMUTABLE
SET search_path TO 'public'
AS $function$
  SELECT CASE p_table
    WHEN 'invoices' THEN
      NOT EXISTS (SELECT 1 FROM jsonb_each(p_new) n
                   WHERE n.value IS DISTINCT FROM p_old->n.key
                     AND n.key <> ALL (ARRAY['vehicle_no','transport','eway_no','irn','signed_qr','ack_no','ack_date',
                                             'irn_status','delivery_required','delivery_status','delivery_address',
                                             'delivery_date','delivery_notes','delivery_proof','failed_delivery_reason',
                                             'delivery_zone','vehicle_route_id','paid_amount','payment_status','status',
                                             'updated_at']))
      AND upper(coalesce(p_new->>'status', '')) NOT IN ('CANCELLED', 'CANCELED', 'VOID', 'VOIDED')
      -- a DRAFT issued now is a new invoice, not paperwork (Tester N5a)
      AND NOT (upper(btrim(coalesce(p_old->>'status', ''))) = 'DRAFT'
               AND upper(btrim(coalesce(p_new->>'status', ''))) <> 'DRAFT')
    WHEN 'estimates' THEN
      NOT EXISTS (SELECT 1 FROM jsonb_each(p_new) n
                   WHERE n.value IS DISTINCT FROM p_old->n.key
                     AND n.key <> ALL (ARRAY['status','updated_at']))
      AND upper(coalesce(p_new->>'status', '')) IN ('DRAFT', 'SENT', 'ACCEPTED', 'REJECTED')
    ELSE false END;
$function$;
REVOKE ALL ON FUNCTION public._plan_lock_paperwork_only(text, jsonb, jsonb) FROM PUBLIC, anon, authenticated;

-- Tests change the switch and shop states inside one transaction: this makes
-- the guard read them again. Not callable by apps.
CREATE OR REPLACE FUNCTION public.plan_lock_cache_clear()
RETURNS void
LANGUAGE sql
VOLATILE
SET search_path TO 'public'
AS $function$
  SELECT set_config('plan_lock.sw', '', true),
         set_config('plan_lock.gen', (COALESCE(NULLIF(current_setting('plan_lock.gen', true), ''), '0')::int + 1)::text, true),
         set_config('plan_lock.flagged', '', true),
         set_config('plan_lock.restore_noted', '', true);
$function$;
REVOKE ALL ON FUNCTION public.plan_lock_cache_clear() FROM PUBLIC, anon, authenticated;

-- ── the guard ──────────────────────────────────────────────────────────────
-- Decided by the ROW being written and the SESSION, not by the URL:
--   1. switch off, a restore (allowed; a locked shop gets one RESTORE flag),
--      or a row written by another row's trigger
--      (pg_trigger_depth() > 1: the stock, ledger and line rows of a write
--      that was itself already decided) -> allowed
--   2. not a Data API request (cron, SQL, jobs) -> allowed; the one cron that
--      makes entries (recurring invoices) skips locked shops itself
--   3. the shop is not locked -> allowed. The switch and each shop's answer
--      are read ONCE per transaction and kept in transaction-local settings,
--      so an unlocked shop pays a few setting reads per row, no query and no
--      to_jsonb.
--   4. service role, platform admin, an open RPC proven by its marker,
--      paperwork on an existing invoice / estimate -> allowed
--   5. a login that takes a seat -> refused
--   6. proven live (header x-bill-online or x-live-write = 1 / true, till
--      online, appointment completion, Invoice only, a signed-in invoice POST)
--      -> refused PLAN_ENDED / PLAN-03
--   7. otherwise accepted and flagged in plan_limit_overages (ENTRY /
--      PLAN_ENDED), at most once per entry per day: every row of a direct
--      table request is an entry of its own; inside an RPC the first row it
--      writes stands for the whole call.
CREATE OR REPLACE FUNCTION public._plan_lock_guard()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  v_sw      text;
  v_path    text;
  v_tenant  text;
  v_key     text;
  v_gen     text;
  v_c       text;
  v_locked  boolean;
  v_rpc     text;
  v_headers json;
  v_offline boolean;
  v_live    boolean;
  v_state   jsonb;
  v_row     jsonb;
BEGIN
  -- 1. the switch (once per transaction), restore, derived rows
  v_sw := current_setting('plan_lock.sw', true);
  IF v_sw IS NULL OR v_sw = '' THEN
    v_sw := CASE WHEN public.plan_lock_switch_on() THEN 'on' ELSE 'off' END;
    PERFORM set_config('plan_lock.sw', v_sw, true);
  END IF;
  IF v_sw = 'off' THEN
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
  END IF;
  -- A restore is always allowed (an owner must always get the data back). For
  -- a locked shop ONE flag row says a restore ran (Tester N5b); checked on the
  -- first guarded row of the restore only.
  IF current_setting('app.restoring', true) = 'on' THEN
    IF COALESCE(current_setting('plan_lock.restore_noted', true), '') = '' THEN
      PERFORM set_config('plan_lock.restore_noted', '1', true);
      IF TG_OP = 'DELETE' THEN v_tenant := OLD.tenant_id::text; ELSE v_tenant := NEW.tenant_id::text; END IF;
      IF v_tenant IS NOT NULL AND v_tenant <> '' AND public.shop_plan_locked(v_tenant::uuid) THEN
        INSERT INTO public.plan_limit_overages
          (tenant_id, doc_kind, doc_id, bill_month, used_before, bill_limit, plan, source_app, reason)
        VALUES (v_tenant::uuid, 'ENTRY',
                'restore:' || v_tenant || ':' || to_char(now() AT TIME ZONE 'Asia/Kolkata', 'YYYY-MM-DD'),
                to_char(now() AT TIME ZONE 'Asia/Kolkata', 'YYYY-MM'), 0, 0,
                COALESCE(public.plan_state_of(v_tenant::uuid)->>'last_plan', 'FREE'),
                'RESTORE: shop restored from a backup while the plan had ended', 'PLAN_ENDED')
        ON CONFLICT (doc_kind, doc_id) DO NOTHING;
      END IF;
    END IF;
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
  END IF;
  IF pg_trigger_depth() > 1 THEN
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
  END IF;

  -- 2. not a Data API request
  v_path := current_setting('request.path', true);
  IF v_path IS NULL OR v_path = '' THEN
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
  END IF;

  -- 3. is this shop locked? (once per transaction per shop)
  IF TG_OP = 'DELETE' THEN v_tenant := OLD.tenant_id::text; ELSE v_tenant := NEW.tenant_id::text; END IF;
  IF v_tenant IS NULL OR v_tenant = '' THEN
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
  END IF;
  v_gen := COALESCE(current_setting('plan_lock.gen', true), '');
  v_key := 'plan_lock.t' || translate(v_tenant, '-', '');
  v_c := current_setting(v_key, true);
  IF v_c IS NOT NULL AND v_c <> '' AND split_part(v_c, ':', 1) = v_gen THEN
    v_locked := split_part(v_c, ':', 2) = '1';
  ELSE
    v_locked := public.shop_plan_locked(v_tenant::uuid);
    PERFORM set_config(v_key, v_gen || ':' || CASE WHEN v_locked THEN '1' ELSE '0' END, true);
  END IF;
  IF NOT v_locked THEN
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
  END IF;

  -- locked shop from here on (rare): cost no longer matters much
  -- 4. who and what is open
  IF COALESCE(auth.role(), '') = 'service_role' OR public.is_global_admin() THEN
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
  END IF;
  v_path := ltrim(v_path, '/');
  v_rpc  := CASE WHEN v_path LIKE 'rpc/%' THEN substr(v_path, 5) END;
  IF v_rpc IS NOT NULL AND current_setting('app.plan_lock_open', true) = v_rpc
     AND public.plan_lock_open_rpc(v_rpc) THEN
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
  END IF;
  IF TG_OP = 'UPDATE' AND TG_TABLE_NAME IN ('invoices', 'estimates')
     AND public._plan_lock_paperwork_only(TG_TABLE_NAME, to_jsonb(OLD), to_jsonb(NEW)) THEN
    RETURN NEW;
  END IF;

  v_state := public.plan_state_of(v_tenant::uuid);

  -- 5. logins: refuse only a change that takes a seat (new, re-activated,
  --    un-deleted, moved in, or no longer a platform admin). Never offline.
  IF TG_TABLE_NAME = 'users' THEN
    IF TG_OP = 'DELETE'
       OR NOT public.user_takes_seat(NEW.tenant_id, NEW.status, NEW.deleted_at, NEW.roles)
       OR (TG_OP = 'UPDATE' AND OLD.tenant_id IS NOT DISTINCT FROM NEW.tenant_id
           AND public.user_takes_seat(OLD.tenant_id, OLD.status, OLD.deleted_at, OLD.roles))
       OR (TG_OP = 'INSERT' AND EXISTS (SELECT 1 FROM public.users u WHERE u.id = NEW.id)) THEN
      IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
      RETURN NEW;
    END IF;
    RAISE EXCEPTION 'PLAN_ENDED: This shop''s plan has ended, so no login can be added. Renew the plan to add logins.'
      USING ERRCODE = 'check_violation',
            DETAIL  = json_build_object('code', 'PLAN-03', 'state', v_state)::text,
            HINT    = 'PLAN-03';
  END IF;

  -- 6. proven live, or not?
  v_offline := COALESCE(current_setting('app.till_receive', true) = 'on', false)
            OR COALESCE(NULLIF(current_setting('app.till_offline_accept', true), '') IS NOT NULL, false);
  BEGIN
    v_headers := NULLIF(current_setting('request.headers', true), '')::json;
  EXCEPTION WHEN others THEN
    v_headers := NULL;
  END;
  v_live := NOT v_offline AND COALESCE(
       lower(btrim(v_headers->>'x-bill-online')) IN ('1', 'true')
    OR lower(btrim(v_headers->>'x-live-write')) IN ('1', 'true')
    OR v_rpc IN ('till_process_sale', 'complete_appointment', 'create_invoice_only')
    OR (v_rpc IS NULL AND v_path = 'invoices' AND TG_TABLE_NAME = 'invoices' AND TG_OP = 'INSERT'), false);
  IF v_live THEN
    RAISE EXCEPTION 'PLAN_ENDED: This shop''s plan has ended. Renew the plan to make new entries; everything already saved can still be viewed, printed and shared.'
      USING ERRCODE = 'check_violation',
            DETAIL  = json_build_object('code', 'PLAN-03', 'state', v_state)::text,
            HINT    = 'PLAN-03';
  END IF;

  -- 7. accepted: flag it, at most once per entry per day
  IF v_rpc IS NULL OR COALESCE(current_setting('plan_lock.flagged', true), '') <> '1' THEN
    v_row := CASE WHEN TG_OP = 'DELETE' THEN to_jsonb(OLD) ELSE to_jsonb(NEW) END;
    INSERT INTO public.plan_limit_overages
      (tenant_id, doc_kind, doc_id, bill_month, used_before, bill_limit, plan, source_app, reason)
    VALUES (v_tenant::uuid, 'ENTRY',
            TG_TABLE_NAME || ':' || COALESCE(v_row->>'id', '?') || ':' || to_char(now() AT TIME ZONE 'Asia/Kolkata', 'YYYY-MM-DD'),
            to_char(now() AT TIME ZONE 'Asia/Kolkata', 'YYYY-MM'), 0, 0,
            COALESCE(v_state->>'last_plan', 'FREE'), left(TG_OP || ' ' || v_path, 120), 'PLAN_ENDED')
    ON CONFLICT (doc_kind, doc_id) DO NOTHING;
    IF v_rpc IS NOT NULL THEN
      PERFORM set_config('plan_lock.flagged', '1', true);
    END IF;
  END IF;

  IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
  RETURN NEW;
END
$function$;
REVOKE ALL ON FUNCTION public._plan_lock_guard() FROM PUBLIC, anon, authenticated;

-- ── which tables carry the guard ───────────────────────────────────────────
-- Every shop table (has tenant_id) is in exactly one class; the full table is
-- in the PR. ENTRY and DERIVED carry the guard; the others never do.
--   ENTRY    a person makes or changes business here
--   DERIVED  normally written by another write's triggers or RPC (stock,
--            ledger, lines); a write that arrives here DIRECTLY from a client
--            is decided like an entry
--   OPEN     collecting and paying what is owed, reminders, the IRN of an
--            existing invoice, notes and attachments: open by design
--   SETUP    shop settings and masters (accounts, tax rates, locations,
--            categories, price lists, tills, vehicles): open
--   PLATFORM ours, not the shop's (billing, logs, sharing, restore, till
--            intake records): never guarded
-- "zy": runs before the bill cap guard (trg_zz_plan_bill_cap) and the login
-- cap guard, so a locked shop gets the "plan ended" answer, not a limit.
DO $do$
DECLARE
  v_tbl     text;
  v_missing text[] := ARRAY[]::text[];
BEGIN
  FOREACH v_tbl IN ARRAY ARRAY[
    -- ENTRY
    'sales','sale_items','sales_returns','sales_return_items','invoices','estimates','estimate_items',
    'purchases','purchase_returns','purchase_orders','purchase_order_items','expenses',
    'recurring_expense_templates','recurring_invoice_templates','products','product_aliases','serial_numbers',
    'bom','bom_components','clients','suppliers','stock_transfers','stock_transfer_items','payroll','employees',
    'attendance','staff_advances','staff_advance_entries','mechanic_payments','orders','sale_orders',
    'sale_order_items','routes','route_stops','production_orders','production_order_materials','production_costs',
    'delivery_challans','delivery_challan_items','appointments','kot_tickets','table_orders','van_damage_records',
    'bank_transactions','loan_accounts','loan_transactions','users',
    -- DERIVED
    'account_transactions','day_book','gl_journals','gl_lines','inventory_balances','movement_log',
    'product_batches','sale_batch_consumption','sale_item_serials','warehouse_stock','vehicle_stock_movements',
    'loyalty_transactions','van_trip_stock_log']
  LOOP
    IF to_regclass('public.' || v_tbl) IS NULL
       OR NOT EXISTS (SELECT 1 FROM pg_attribute a WHERE a.attrelid = ('public.' || v_tbl)::regclass
                        AND a.attname = 'tenant_id' AND NOT a.attisdropped) THEN
      v_missing := v_missing || v_tbl;
      CONTINUE;
    END IF;
    EXECUTE format('DROP TRIGGER IF EXISTS trg_zy_plan_lock ON public.%I', v_tbl);
    EXECUTE format('CREATE TRIGGER trg_zy_plan_lock BEFORE INSERT OR UPDATE OR DELETE ON public.%I
                    FOR EACH ROW EXECUTE FUNCTION public._plan_lock_guard()', v_tbl);
  END LOOP;
  IF cardinality(v_missing) > 0 THEN
    -- Named, not silent: check this list after applying (see the PR).
    RAISE NOTICE 'plan lock: tables not present here, no guard placed: %', v_missing;
  END IF;
END
$do$;

-- Deletes (Tester N1). BEFORE row triggers fire in name order, and
-- trg_soft_delete (soft_delete_row) sorts before trg_zy_plan_lock: it turns a
-- DELETE into an UPDATE at trigger depth 2 and cancels the delete, so the main
-- guard never saw it. Every guarded table with a BEFORE DELETE trigger that
-- sorts ahead of trg_zy_plan_lock gets the same guard on DELETE under a name
-- that sorts first ("0_..."). A delete is then decided like any entry:
-- refused when live, flagged otherwise; restore, service role, cron and
-- derived rows as before. (trg_zy_plan_lock keeps its name: it must stay
-- before trg_zz_plan_bill_cap.) If the early trigger does not cancel, the
-- main guard decides the same row again: same answer, same flag (doc_id is
-- unique), so nothing doubles.
DO $dl$
DECLARE
  r record;
BEGIN
  FOR r IN
    SELECT DISTINCT c.relname
      FROM pg_trigger g JOIN pg_class c ON c.oid = g.tgrelid
     WHERE g.tgname = 'trg_zy_plan_lock' AND c.relnamespace = 'public'::regnamespace
       AND EXISTS (SELECT 1 FROM pg_trigger t
                    WHERE t.tgrelid = g.tgrelid AND NOT t.tgisinternal
                      AND (t.tgtype & 1) = 1 AND (t.tgtype & 2) <> 0 AND (t.tgtype & 8) <> 0
                      AND t.tgname NOT IN ('trg_zy_plan_lock', '0_plan_lock_delete')
                      AND t.tgname COLLATE "C" < 'trg_zy_plan_lock')
  LOOP
    EXECUTE format('DROP TRIGGER IF EXISTS "0_plan_lock_delete" ON public.%I', r.relname);
    EXECUTE format('CREATE TRIGGER "0_plan_lock_delete" BEFORE DELETE ON public.%I
                    FOR EACH ROW EXECUTE FUNCTION public._plan_lock_guard()', r.relname);
  END LOOP;
END
$dl$;

-- ── cron: recurring invoices ───────────────────────────────────────────────
-- generate_due_recurring_invoices (cron, no request) makes invoices from the
-- shop's templates. For a locked shop it now skips the template (next_run is
-- not moved, so after renewing the due invoice is made once) and records ONE
-- row per template per day: doc_kind SKIPPED, reason PLAN_ENDED. Inserted into
-- the live body after its loop header; the rest of the body is unchanged.
DO $cr$
DECLARE
  v_oid  oid;
  v_src  text;
  v_def  text;
  v_old  text := E'\n  loop\n';
  v_new  text := E'\n  loop\n'
    '    -- plan lock (20270210): no new invoices for a shop whose plan has ended\n'
    '    if public.shop_plan_locked(t.tenant_id::uuid) then\n'
    '      insert into public.plan_limit_overages\n'
    '        (tenant_id, doc_kind, doc_id, bill_month, used_before, bill_limit, plan, source_app, reason)\n'
    '      values (t.tenant_id::uuid, ''SKIPPED'',\n'
    '              ''recurring_invoice_templates:'' || t.id || '':'' || to_char(now() at time zone ''Asia/Kolkata'', ''YYYY-MM-DD''),\n'
    '              to_char(now() at time zone ''Asia/Kolkata'', ''YYYY-MM''), 0, 0,\n'
    '              coalesce(public.plan_state_of(t.tenant_id::uuid)->>''last_plan'', ''FREE''),\n'
    '              ''cron generate_due_recurring_invoices: not made, plan ended'', ''PLAN_ENDED'')\n'
    '      on conflict (doc_kind, doc_id) do nothing;\n'
    '      continue;\n'
    '    end if;\n';
BEGIN
  SELECT p.oid, p.prosrc INTO v_oid, v_src FROM pg_proc p
   WHERE p.pronamespace = 'public'::regnamespace AND p.proname = 'generate_due_recurring_invoices';
  IF v_oid IS NULL THEN
    RAISE NOTICE 'plan lock: generate_due_recurring_invoices not found, nothing to change';
    RETURN;
  END IF;
  IF position('plan lock (20270210)' in v_src) > 0 THEN
    RETURN;  -- already there
  END IF;
  IF (length(v_src) - length(replace(v_src, v_old, ''))) / length(v_old) <> 1 THEN
    RAISE EXCEPTION 'plan lock: loop anchor not found exactly once in generate_due_recurring_invoices';
  END IF;
  v_def := pg_get_functiondef(v_oid);
  IF (length(v_def) - length(replace(v_def, v_src, ''))) / length(v_src) <> 1 THEN
    RAISE EXCEPTION 'plan lock: body of generate_due_recurring_invoices not found exactly once';
  END IF;
  EXECUTE replace(v_def, v_src, replace(v_src, v_old, v_new));
END
$cr$;

-- After renewing (Tester N2): a template that was skipped for a lock makes ONE
-- invoice on its first run, and next_run moves to the first period boundary
-- after today: the months the shop was locked are not billed afterwards. Only
-- templates with a SKIPPED / PLAN_ENDED row dated on or after their next_run
-- change; catch-up for shops that were never locked is as before.
DO $cu$
DECLARE
  v_oid  oid;
  v_src  text;
  v_old  text := E'          next_run = case when frequency = ''WEEKLY''\n'
                  '                          then next_run + interval ''7 days''\n'
                  '                          else next_run + interval ''1 month'' end\n';
  v_new  text := E'          next_run = case\n'
                  '            -- plan lock catch-up (20270210): skipped while locked -> next boundary after today\n'
                  '            when exists (select 1 from public.plan_limit_overages o\n'
                  '                          where o.tenant_id = t.tenant_id::uuid and o.doc_kind = ''SKIPPED''\n'
                  '                            and o.reason = ''PLAN_ENDED''\n'
                  '                            and o.doc_id like ''recurring_invoice_templates:'' || t.id || '':%''\n'
                  '                            and right(o.doc_id, 10) >= to_char(t.next_run, ''YYYY-MM-DD''))\n'
                  '              then (select min(d)::date from generate_series(t.next_run::timestamp,\n'
                  '                      current_date + interval ''2 months'',\n'
                  '                      case when frequency = ''WEEKLY'' then interval ''7 days'' else interval ''1 month'' end) d\n'
                  '                     where d::date > current_date)\n'
                  '            when frequency = ''WEEKLY''\n'
                  '                          then next_run + interval ''7 days''\n'
                  '                          else next_run + interval ''1 month'' end\n';
BEGIN
  SELECT p.oid, p.prosrc INTO v_oid, v_src FROM pg_proc p
   WHERE p.pronamespace = 'public'::regnamespace AND p.proname = 'generate_due_recurring_invoices';
  IF v_oid IS NULL OR position('plan lock catch-up (20270210)' in v_src) > 0 THEN
    RETURN;
  END IF;
  IF (length(v_src) - length(replace(v_src, v_old, ''))) / length(v_old) <> 1 THEN
    RAISE EXCEPTION 'plan lock: next_run anchor not found exactly once in generate_due_recurring_invoices';
  END IF;
  EXECUTE replace(pg_get_functiondef(v_oid), v_src, replace(v_src, v_old, v_new));
END
$cu$;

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
  -- entries_after_end: distinct entries a person would recognise (table + id),
  -- however many days they were touched; not the cron skip records, not a
  -- restore note. A bulk call of a non-open RPC is flagged by its first row,
  -- so it counts once.
  SELECT count(*) FILTER (WHERE o.reason <> 'PLAN_ENDED' AND o.bill_month = v_month)::int,
         -- doc_id is <table>:<id>:<day>; an id may itself hold ':' (Tester
         -- N4), so only the last part (the day) is dropped
         count(DISTINCT regexp_replace(o.doc_id, ':[^:]*$', ''))
           FILTER (WHERE o.reason = 'PLAN_ENDED' AND o.doc_kind = 'ENTRY' AND o.doc_id NOT LIKE 'restore:%')::int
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

COMMIT;
