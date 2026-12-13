-- Till shifts, till registration, the till's spare key, and its status call
-- ============================================================================
--
-- Follows 20270184_till_sales.sql (needs till_bill_exceptions and its
-- helpers). Contract: docs/till-server-contract.md. Nothing web or phone
-- calls changes; no column is added to an existing table.
--
-- 1. SHIFTS (till_shift_sessions). One row per shift per till, keyed by the
--    till's own id, so open and close are idempotent. At close the server
--    works out what the drawer should hold from the bills it HAS for that
--    shift (opening cash + each payment method as tendered on
--    till_sales.payments, voided bills left out) next to the till's own
--    figure and the count. Closed with bills still missing -> provisional;
--    sending the same close again re-works it out and makes it final once
--    every bill is in. A counted <> expected difference is flagged
--    (SHIFT_DIFFERENCE). Drawer counts write NO money: the books only move
--    through bills, as everywhere else.
--
-- 2. REGISTRATION. till_register = register_device(id, 'DESKTOP', label)
--    (20270120, on production since 6 Dec): the till's prefix C1, C2, ...
--    handed out once, plus the highest bill number the server has seen per
--    year, so a reinstalled till can tell where it stopped.
--
-- 3. SPARE KEY (decision 7, option A). _till_key_escrow keeps a copy of each
--    till's database key, WRAPPED by the till-key edge function with a key
--    the database never sees (secret TILL_KEY_WRAP_KEY; docs/till-key-escrow.md).
--    The database accepts and returns only the function's envelope
--    ('tkw1.<kid>.<nonce>.<ciphertext>', enforced by a CHECK on the table and
--    by till_key_deposit), so neither a dump nor a direct RPC call yields a
--    usable key. The till calls the function, never these RPCs; the function
--    calls them with the caller's own JWT, so the rules below still decide.
--    Any signed-in login of the shop may deposit for a till REGISTERED to
--    that shop (the till runs as a cashier); keys are only added, never
--    replaced (a new key is a new version; "same key again" is decided by a
--    keyed fingerprint the function makes). Only the shop's OWNER may fetch,
--    only within 10 minutes of signing in (or with a second factor), at most
--    5 fetches per shop per hour, and every call, allowed or refused, is
--    logged (no key material in the log). Refusals are RETURNED ({ok:false,
--    reason}) so the log row is kept. Leading underscores: never in shop
--    backups, no grants to anon or authenticated.
--
-- 4. till_status: plan, offline allowance (7 or 30 days, as web and phone),
--    server time, the till's series and the shop settings the till needs.
--
-- Backups: till_shift_sessions is added to shop_backup_excluded() (a backup
-- lacking a shop table is refused by restore). The key tables are '_'.

DO $chk$
BEGIN
  IF to_regclass('public.till_bill_exceptions') IS NULL THEN
    RAISE EXCEPTION '20270184_till_sales must be applied first';
  END IF;
  IF to_regclass('public.till_shift_sessions') IS NOT NULL OR to_regclass('public._till_key_escrow') IS NOT NULL THEN
    RAISE EXCEPTION 'till_shift_sessions or _till_key_escrow already exists: this migration has run';
  END IF;
  IF to_regprocedure('public._escrow_owner_tenant()') IS NULL OR to_regprocedure('public.register_device(uuid,text,text)') IS NULL THEN
    RAISE EXCEPTION '_escrow_owner_tenant (20270123) and register_device (20270120) are required';
  END IF;
END
$chk$;

-- ── 1. shifts ───────────────────────────────────────────────────────────────
CREATE TABLE public.till_shift_sessions (
  id               uuid        PRIMARY KEY,
  tenant_id        uuid        NOT NULL REFERENCES public.tenants(id) ON DELETE CASCADE,
  device_id        uuid        NOT NULL,
  cashier_id       text,
  opened_by        text        NOT NULL,
  opened_at        timestamptz NOT NULL,
  opening_cash     numeric     NOT NULL CHECK (opening_cash >= 0),
  closed_at        timestamptz,
  closed_by        text,
  counted          jsonb,
  expected_client  jsonb,
  expected_server  jsonb,
  difference       jsonb,
  bills_on_till    integer,
  bills_on_server  integer,
  provisional      boolean,
  note             text,
  open_payload     jsonb       NOT NULL,
  close_payload    jsonb,
  created_at       timestamptz NOT NULL DEFAULT now(),
  updated_at       timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX till_shift_sessions_device ON public.till_shift_sessions (tenant_id, device_id, opened_at DESC);
ALTER TABLE public.till_shift_sessions ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.till_shift_sessions FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.till_shift_sessions TO authenticated;
GRANT ALL ON public.till_shift_sessions TO service_role;
CREATE POLICY till_shift_sessions_read ON public.till_shift_sessions FOR SELECT TO authenticated
  USING (tenant_id = public.current_tenant_id());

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
  IF position('''till_shift_sessions''' in v_src) = 0 THEN
    EXECUTE format($f$CREATE OR REPLACE FUNCTION public.shop_backup_excluded()
RETURNS text[] LANGUAGE sql IMMUTABLE AS %L$f$,
      replace(v_src, v_old, ', ''till_shift_sessions''' || v_old));
  END IF;
END $p$;

-- {method: amount} with every amount >= 0, rounded to the paisa; NULL if bad.
CREATE FUNCTION public._till_amounts(p jsonb)
 RETURNS jsonb
 LANGUAGE sql
 IMMUTABLE
AS $function$
  SELECT CASE
    WHEN p IS NULL OR jsonb_typeof(p) = 'null' THEN '{}'::jsonb
    WHEN jsonb_typeof(p) <> 'object' THEN NULL
    WHEN EXISTS (SELECT 1 FROM jsonb_each(p) x
                  WHERE upper(x.key) NOT IN ('CASH','UPI','CARD','BANK','CHEQUE')
                     OR public._till_num(x.value) IS NULL OR public._till_num(x.value) < 0) THEN NULL
    ELSE (SELECT COALESCE(jsonb_object_agg(upper(x.key), ROUND(public._till_num(x.value), 2)), '{}'::jsonb) FROM jsonb_each(p) x)
  END
$function$;
REVOKE ALL ON FUNCTION public._till_amounts(jsonb) FROM PUBLIC, anon, authenticated;

-- What the drawer should hold for a shift, from the bills the server has.
CREATE FUNCTION public._till_shift_expected(p_tenant uuid, p_shift uuid, p_opening numeric)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO 'public'
AS $function$
  WITH pay AS (
    SELECT upper(p.x ->> 'method') AS m, sum((p.x ->> 'amount')::numeric) AS a
      FROM public.till_sales ts
      JOIN public.sales s ON s.id = ts.sale_id AND s.tenant_id = ts.tenant_id
     CROSS JOIN LATERAL jsonb_array_elements(ts.payments) AS p(x)
     WHERE ts.tenant_id = p_tenant AND ts.shift_id = p_shift
       AND s.voided_at IS NULL AND s.deleted_at IS NULL
       AND upper(p.x ->> 'method') <> 'CREDIT'
     GROUP BY 1
  )
  SELECT jsonb_build_object('CASH', p_opening + COALESCE((SELECT a FROM pay WHERE m = 'CASH'), 0))
         || COALESCE((SELECT jsonb_object_agg(m, a) FROM pay WHERE m <> 'CASH'), '{}'::jsonb)
$function$;
REVOKE ALL ON FUNCTION public._till_shift_expected(uuid, uuid, numeric) FROM PUBLIC, anon, authenticated;

CREATE FUNCTION public.till_shift_open(p_shift jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_uid    text := (auth.uid())::text;
  v_tenant uuid := public.current_tenant_id();
  v_id     uuid;
  v_row    public.till_shift_sessions;
  v_found  boolean;
  v_device uuid;
  v_open   numeric;
  v_state  text; v_err text; v_code text; v_exc uuid;
BEGIN
  IF v_uid IS NULL OR v_tenant IS NULL THEN
    RAISE EXCEPTION 'Access denied' USING ERRCODE = 'insufficient_privilege';
  END IF;
  IF COALESCE(p_shift ->> 'shift_id', '') !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
    RAISE EXCEPTION 'TILL_BILL_INVALID: shift_id must be a uuid' USING ERRCODE = 'invalid_parameter_value';
  END IF;
  v_id := (p_shift ->> 'shift_id')::uuid;
  PERFORM pg_advisory_xact_lock(hashtextextended('till_shift:' || v_id::text, 0));
  SELECT * INTO v_row FROM public.till_shift_sessions WHERE id = v_id;
  v_found := FOUND;
  IF v_found AND v_row.tenant_id = v_tenant THEN
    RETURN jsonb_build_object('ok', true, 'duplicate', true, 'shift_id', v_id, 'opened_at', v_row.opened_at,
                              'opening_cash', v_row.opening_cash, 'server_time', now());
  END IF;
  BEGIN
    IF v_found THEN
      RAISE EXCEPTION 'TILL_SALE_ID_TAKEN: this shift id is already used; make a new id' USING ERRCODE = 'unique_violation';
    END IF;
    IF COALESCE(p_shift ->> 'device_id', '') !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
       OR NOT EXISTS (SELECT 1 FROM public._shop_devices WHERE tenant_id = v_tenant
                         AND device_id = (p_shift ->> 'device_id')::uuid AND kind = 'DESKTOP') THEN
      RAISE EXCEPTION 'TILL_DEVICE_UNKNOWN: this till is not registered to this shop' USING ERRCODE = 'invalid_parameter_value';
    END IF;
    v_device := (p_shift ->> 'device_id')::uuid;
    v_open := public._till_num(p_shift -> 'opening_cash');
    IF v_open IS NULL OR v_open < 0 THEN
      RAISE EXCEPTION 'TILL_BILL_INVALID: opening_cash must be 0 or more' USING ERRCODE = 'invalid_parameter_value';
    END IF;
    IF COALESCE(p_shift ->> 'opened_at', '') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}[T ][0-9]{2}:[0-9]{2}' THEN
      RAISE EXCEPTION 'TILL_BILL_INVALID: opened_at must be an ISO date and time with its offset' USING ERRCODE = 'invalid_parameter_value';
    END IF;
    INSERT INTO public.till_shift_sessions (id, tenant_id, device_id, cashier_id, opened_by, opened_at, opening_cash, open_payload)
    VALUES (v_id, v_tenant, v_device, NULLIF(p_shift ->> 'cashier_id', ''), v_uid,
            (p_shift ->> 'opened_at')::timestamptz, ROUND(v_open, 2), p_shift)
    RETURNING * INTO v_row;
    UPDATE public.till_bill_exceptions SET status = 'RESOLVED', resolved_at = now(), resolved_by = v_uid,
           resolution_note = 'Accepted when sent again'
     WHERE tenant_id = v_tenant AND op = 'SHIFT_OPEN' AND ref_id = v_id::text AND kind = 'REFUSED' AND status = 'OPEN';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE, v_err = MESSAGE_TEXT;
    IF public._till_retryable(v_state) THEN RAISE; END IF;
    v_code := public._till_code(v_err, v_state, 'SERVER_REFUSED');
    v_exc := public._till_flag(v_tenant, 'SHIFT_OPEN', v_id::text, NULL, NULL, NULL, 'REFUSED', v_code, v_err,
                               jsonb_build_object('sqlstate', v_state), p_shift);
    RETURN jsonb_build_object('ok', false, 'refused', true, 'shift_id', v_id, 'code', v_code, 'message', v_err,
                              'exception_id', v_exc, 'server_time', now());
  END;
  RETURN jsonb_build_object('ok', true, 'duplicate', false, 'shift_id', v_id, 'opened_at', v_row.opened_at,
                            'opening_cash', v_row.opening_cash, 'server_time', now());
END
$function$;

CREATE FUNCTION public.till_shift_close(p_shift jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_uid     text := (auth.uid())::text;
  v_tenant  uuid := public.current_tenant_id();
  v_id      uuid;
  v_row     public.till_shift_sessions;
  v_counted jsonb;
  v_client  jsonb;
  v_exp     jsonb;
  v_diff    jsonb;
  v_on_till int;
  v_on_srv  int;
  v_dup     boolean := false;
  v_state   text; v_err text; v_code text; v_exc uuid;
BEGIN
  IF v_uid IS NULL OR v_tenant IS NULL THEN
    RAISE EXCEPTION 'Access denied' USING ERRCODE = 'insufficient_privilege';
  END IF;
  IF COALESCE(p_shift ->> 'shift_id', '') !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
    RAISE EXCEPTION 'TILL_BILL_INVALID: shift_id must be a uuid' USING ERRCODE = 'invalid_parameter_value';
  END IF;
  v_id := (p_shift ->> 'shift_id')::uuid;
  PERFORM pg_advisory_xact_lock(hashtextextended('till_shift:' || v_id::text, 0));
  BEGIN
    SELECT * INTO v_row FROM public.till_shift_sessions WHERE id = v_id AND tenant_id = v_tenant FOR UPDATE;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'TILL_SHIFT_UNKNOWN: the server has no open shift % for this shop (send the open first)', v_id
        USING ERRCODE = 'no_data_found';
    END IF;
    v_on_srv := (SELECT count(*) FROM public.till_sales WHERE tenant_id = v_tenant AND shift_id = v_id);
    v_exp := public._till_shift_expected(v_tenant, v_id, v_row.opening_cash);

    IF v_row.closed_at IS NOT NULL THEN
      -- A repeat: the count stands; the server's figures are worked out again,
      -- so a provisional close becomes final once every bill has arrived.
      v_dup := true;
      v_counted := v_row.counted;
      v_on_till := v_row.bills_on_till;
    ELSE
      v_counted := public._till_amounts(p_shift -> 'counted');
      v_client  := public._till_amounts(p_shift -> 'expected');
      IF v_counted IS NULL OR v_client IS NULL THEN
        RAISE EXCEPTION 'TILL_BILL_INVALID: counted and expected are {method: amount} with CASH, UPI, CARD, BANK, CHEQUE and amounts of 0 or more'
          USING ERRCODE = 'invalid_parameter_value';
      END IF;
      IF COALESCE(p_shift ->> 'closed_at', '') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}[T ][0-9]{2}:[0-9]{2}' THEN
        RAISE EXCEPTION 'TILL_BILL_INVALID: closed_at must be an ISO date and time with its offset' USING ERRCODE = 'invalid_parameter_value';
      END IF;
      v_on_till := COALESCE(public._till_num(p_shift -> 'bills_on_till'), 0)::int;
    END IF;

    SELECT COALESCE(jsonb_object_agg(k, ROUND(COALESCE((v_counted ->> k)::numeric, 0) - COALESCE((v_exp ->> k)::numeric, 0), 2)), '{}'::jsonb)
      INTO v_diff
      FROM (SELECT jsonb_object_keys(v_counted) AS k UNION SELECT jsonb_object_keys(v_exp)) keys;

    UPDATE public.till_shift_sessions
       SET closed_at       = CASE WHEN v_dup THEN closed_at ELSE (p_shift ->> 'closed_at')::timestamptz END,
           closed_by       = CASE WHEN v_dup THEN closed_by ELSE v_uid END,
           counted         = v_counted,
           expected_client = CASE WHEN v_dup THEN expected_client ELSE v_client END,
           expected_server = v_exp,
           difference      = v_diff,
           bills_on_till   = v_on_till,
           bills_on_server = v_on_srv,
           provisional     = v_on_srv < v_on_till,
           note            = CASE WHEN v_dup THEN note ELSE NULLIF(left(p_shift ->> 'note', 500), '') END,
           close_payload   = CASE WHEN v_dup THEN close_payload ELSE p_shift END,
           updated_at      = now()
     WHERE id = v_id
     RETURNING * INTO v_row;

    IF EXISTS (SELECT 1 FROM jsonb_each_text(v_diff) d WHERE d.value::numeric <> 0) THEN
      PERFORM public._till_flag(v_tenant, 'SHIFT_CLOSE', v_id::text, NULL, v_row.device_id, NULL, 'SHIFT_DIFFERENCE',
        'SHIFT_DIFFERENCE',
        CASE WHEN v_row.provisional THEN 'Drawer count differs from what the server expects (provisional: bills still to arrive)'
             ELSE 'Drawer count differs from what the server expects' END,
        jsonb_build_object('counted', v_counted, 'expected_server', v_exp, 'difference', v_diff,
                           'provisional', v_row.provisional, 'bills_on_till', v_on_till, 'bills_on_server', v_on_srv), NULL);
    ELSE
      UPDATE public.till_bill_exceptions SET status = 'RESOLVED', resolved_at = now(), resolved_by = v_uid,
             resolution_note = 'Count matched once every bill arrived'
       WHERE tenant_id = v_tenant AND op = 'SHIFT_CLOSE' AND ref_id = v_id::text AND kind = 'SHIFT_DIFFERENCE' AND status = 'OPEN';
    END IF;
    UPDATE public.till_bill_exceptions SET status = 'RESOLVED', resolved_at = now(), resolved_by = v_uid,
           resolution_note = 'Accepted when sent again'
     WHERE tenant_id = v_tenant AND op = 'SHIFT_CLOSE' AND ref_id = v_id::text AND kind = 'REFUSED' AND status = 'OPEN';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE, v_err = MESSAGE_TEXT;
    IF public._till_retryable(v_state) THEN RAISE; END IF;
    v_code := public._till_code(v_err, v_state, 'SERVER_REFUSED');
    v_exc := public._till_flag(v_tenant, 'SHIFT_CLOSE', v_id::text, NULL, NULL, NULL, 'REFUSED', v_code, v_err,
                               jsonb_build_object('sqlstate', v_state), p_shift);
    RETURN jsonb_build_object('ok', false, 'refused', true, 'shift_id', v_id, 'code', v_code, 'message', v_err,
                              'exception_id', v_exc, 'server_time', now());
  END;
  RETURN jsonb_build_object('ok', true, 'duplicate', v_dup, 'shift_id', v_id,
    'counted', v_row.counted, 'expected_server', v_row.expected_server, 'expected_client', v_row.expected_client,
    'difference', v_row.difference, 'bills_on_till', v_row.bills_on_till, 'bills_on_server', v_row.bills_on_server,
    'provisional', v_row.provisional, 'server_time', now());
END
$function$;

-- ── 2. registration ─────────────────────────────────────────────────────────
CREATE FUNCTION public.till_register(p_device_id uuid, p_label text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_tenant uuid := public.current_tenant_id();
  v_r      jsonb;
BEGIN
  IF v_tenant IS NULL OR auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Access denied' USING ERRCODE = 'insufficient_privilege';
  END IF;
  -- register_device: idempotent per device, one prefix per device, never reused.
  v_r := public.register_device(p_device_id, 'DESKTOP', p_label);
  RETURN v_r || jsonb_build_object(
    'tenant_id', v_tenant,
    'key_versions', (SELECT count(*) FROM public._till_key_escrow
                      WHERE tenant_id = v_tenant AND device_id = p_device_id AND revoked_at IS NULL),
    'server_time', now());
END
$function$;

-- ── 3. the spare key ────────────────────────────────────────────────────────
CREATE TABLE public._till_key_escrow (
  tenant_id    uuid        NOT NULL,
  device_id    uuid        NOT NULL,
  version      integer     NOT NULL CHECK (version >= 1),
  -- Only the till-key function's envelope: tkw1.<kid>.<nonce>.<ciphertext+tag>
  -- (a 16 to 256 byte key). A raw key cannot be stored, by anyone.
  -- (Postgres regexes stop at {,255}: the ciphertext's upper bound is the length cap.)
  wrapped_key  text        NOT NULL CHECK (wrapped_key ~ '^tkw1\.[0-9a-f]{8}\.[A-Za-z0-9_-]{16}\.[A-Za-z0-9_-]{43,}$'
                                           AND length(wrapped_key) <= 394),
  -- HMAC-SHA256 by the function's key (base64url): "same key again?" only.
  key_fp       text        NOT NULL CHECK (key_fp ~ '^[A-Za-z0-9_-]{43}$'),
  deposited_by text        NOT NULL,
  deposited_at timestamptz NOT NULL DEFAULT now(),
  revoked_at   timestamptz,
  revoked_by   text,
  PRIMARY KEY (tenant_id, device_id, version)
);
CREATE TABLE public._till_key_escrow_log (
  id        bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  tenant_id uuid,
  device_id uuid,
  actor     text,
  action    text        NOT NULL,
  version   integer,
  outcome   text        NOT NULL,
  at        timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX _till_key_escrow_log_rate ON public._till_key_escrow_log (tenant_id, action, at);
ALTER TABLE public._till_key_escrow     ENABLE ROW LEVEL SECURITY;
ALTER TABLE public._till_key_escrow_log ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public._till_key_escrow, public._till_key_escrow_log FROM PUBLIC, anon, authenticated;

CREATE FUNCTION public._till_key_log(p_tenant uuid, p_device uuid, p_action text, p_version integer, p_outcome text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
BEGIN
  INSERT INTO public._till_key_escrow_log (tenant_id, device_id, actor, action, version, outcome)
  VALUES (COALESCE(p_tenant, public.current_tenant_id()), p_device, (auth.uid())::text, p_action, p_version, p_outcome);
  RETURN CASE WHEN p_outcome = 'ok' THEN jsonb_build_object('ok', true)
              ELSE jsonb_build_object('ok', false, 'reason', p_outcome) END;
END
$function$;
REVOKE ALL ON FUNCTION public._till_key_log(uuid, uuid, text, integer, text) FROM PUBLIC, anon, authenticated;

-- Two steps, both made by the till-key function with the caller's JWT:
--   1. (p_device_id, p_key_fp): same live key already held -> duplicate;
--      else {ready, tenant_id, next_version} so the function can bind the
--      shop, till and version into the wrap. Logged as outcome 'ready'.
--   2. (+ p_version, p_wrapped_key): stores the envelope as that version, or
--      'version_conflict' if another deposit got there first (the function
--      starts again). Anything that is not a tkw1 envelope -> 'not_wrapped'.
-- A raw key is never accepted, and the old (uuid, text, text) form is gone.
DROP FUNCTION IF EXISTS public.till_key_deposit(uuid, text, text);
CREATE FUNCTION public.till_key_deposit(p_device_id uuid, p_key_fp text, p_version integer DEFAULT NULL::integer,
                                        p_wrapped_key text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_tenant uuid := public.current_tenant_id();
  v_dup    integer;
  v_next   integer;
BEGIN
  IF v_tenant IS NULL OR auth.uid() IS NULL THEN
    RETURN public._till_key_log(NULL, p_device_id, 'deposit', NULL, 'not_signed_in');
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public._shop_devices WHERE tenant_id = v_tenant AND device_id = p_device_id AND kind = 'DESKTOP') THEN
    RETURN public._till_key_log(v_tenant, p_device_id, 'deposit', NULL, 'device_unknown');
  END IF;
  IF p_key_fp IS NULL OR p_key_fp !~ '^[A-Za-z0-9_-]{43}$' OR (p_wrapped_key IS NULL) <> (p_version IS NULL) THEN
    RETURN public._till_key_log(v_tenant, p_device_id, 'deposit', NULL, 'invalid');
  END IF;
  IF p_wrapped_key IS NOT NULL AND (p_wrapped_key !~ '^tkw1\.[0-9a-f]{8}\.[A-Za-z0-9_-]{16}\.[A-Za-z0-9_-]{43,}$'
                                    OR length(p_wrapped_key) > 394) THEN
    RETURN public._till_key_log(v_tenant, p_device_id, 'deposit', NULL, 'not_wrapped');
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('till_key:' || v_tenant::text || ':' || p_device_id::text, 0));
  SELECT max(version) FILTER (WHERE key_fp = p_key_fp AND revoked_at IS NULL), COALESCE(max(version), 0) + 1
    INTO v_dup, v_next
    FROM public._till_key_escrow WHERE tenant_id = v_tenant AND device_id = p_device_id;
  IF v_dup IS NOT NULL THEN
    PERFORM public._till_key_log(v_tenant, p_device_id, 'deposit', v_dup, 'ok');
    RETURN jsonb_build_object('ok', true, 'duplicate', true, 'version', v_dup);
  END IF;
  IF p_wrapped_key IS NULL THEN
    PERFORM public._till_key_log(v_tenant, p_device_id, 'deposit', v_next, 'ready');
    RETURN jsonb_build_object('ok', true, 'duplicate', false, 'ready', true, 'tenant_id', v_tenant, 'next_version', v_next);
  END IF;
  IF p_version <> v_next THEN
    RETURN public._till_key_log(v_tenant, p_device_id, 'deposit', p_version, 'version_conflict')
           || jsonb_build_object('next_version', v_next);
  END IF;
  INSERT INTO public._till_key_escrow (tenant_id, device_id, version, wrapped_key, key_fp, deposited_by)
  VALUES (v_tenant, p_device_id, v_next, p_wrapped_key, p_key_fp, (auth.uid())::text);
  PERFORM public._till_key_log(v_tenant, p_device_id, 'deposit', v_next, 'ok');
  RETURN jsonb_build_object('ok', true, 'duplicate', false, 'version', v_next);
END
$function$;

CREATE FUNCTION public.till_key_fetch(p_device_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_t      uuid := public._escrow_owner_tenant();
  v_claims jsonb := NULLIF(current_setting('request.jwt.claims', true), '')::jsonb;
  v_last   bigint;
  v_keys   jsonb;
BEGIN
  IF v_t IS NULL THEN RETURN public._till_key_log(NULL, p_device_id, 'fetch', NULL, 'not_owner'); END IF;
  -- Signed in within the last 10 minutes (any method), or a second factor.
  SELECT max((e ->> 'timestamp')::bigint) INTO v_last
    FROM jsonb_array_elements(CASE WHEN jsonb_typeof(v_claims -> 'amr') = 'array' THEN v_claims -> 'amr' ELSE '[]'::jsonb END) e
   WHERE e ->> 'timestamp' ~ '^[0-9]{1,12}$';
  IF COALESCE(v_claims ->> 'aal', '') <> 'aal2'
     AND (v_last IS NULL OR v_last < extract(epoch FROM now()) - 600) THEN
    RETURN public._till_key_log(v_t, p_device_id, 'fetch', NULL, 'reauth_required');
  END IF;
  IF (SELECT count(*) FROM public._till_key_escrow_log
       WHERE tenant_id = v_t AND action = 'fetch' AND outcome = 'ok' AND at > now() - interval '1 hour') >= 5 THEN
    RETURN public._till_key_log(v_t, p_device_id, 'fetch', NULL, 'rate_limited');
  END IF;
  -- Envelopes only: the till-key function opens them with the shop, till and
  -- version as additional data, so tenant_id is handed back for that.
  SELECT jsonb_agg(jsonb_build_object('version', version, 'wrapped_key', wrapped_key,
                                      'deposited_at', deposited_at) ORDER BY version DESC)
    INTO v_keys
    FROM public._till_key_escrow WHERE tenant_id = v_t AND device_id = p_device_id AND revoked_at IS NULL;
  IF v_keys IS NULL THEN RETURN public._till_key_log(v_t, p_device_id, 'fetch', NULL, 'not_found'); END IF;
  PERFORM public._till_key_log(v_t, p_device_id, 'fetch', (v_keys -> 0 ->> 'version')::int, 'ok');
  RETURN jsonb_build_object('ok', true, 'tenant_id', v_t, 'device_id', p_device_id, 'keys', v_keys);
END
$function$;

CREATE FUNCTION public.till_key_revoke(p_device_id uuid, p_version integer DEFAULT NULL::integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_t uuid := public._escrow_owner_tenant();
  n   int;
BEGIN
  IF v_t IS NULL THEN RETURN public._till_key_log(NULL, p_device_id, 'revoke', p_version, 'not_owner'); END IF;
  UPDATE public._till_key_escrow SET revoked_at = now(), revoked_by = (auth.uid())::text
   WHERE tenant_id = v_t AND device_id = p_device_id AND revoked_at IS NULL
     AND (p_version IS NULL OR version = p_version);
  GET DIAGNOSTICS n = ROW_COUNT;
  RETURN public._till_key_log(v_t, p_device_id, 'revoke', p_version, CASE WHEN n > 0 THEN 'ok' ELSE 'not_found' END);
END
$function$;

CREATE FUNCTION public.till_key_log_list()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_t uuid := public._escrow_owner_tenant();
BEGIN
  IF v_t IS NULL THEN RAISE EXCEPTION 'Access denied' USING ERRCODE = 'insufficient_privilege'; END IF;
  RETURN COALESCE((SELECT jsonb_agg(jsonb_build_object('at', at, 'actor', actor, 'action', action, 'device_id', device_id,
                                                       'version', version, 'outcome', outcome) ORDER BY id DESC)
                     FROM (SELECT * FROM public._till_key_escrow_log WHERE tenant_id = v_t ORDER BY id DESC LIMIT 500) l), '[]'::jsonb);
END
$function$;

-- ── 4. the till's status ────────────────────────────────────────────────────
-- Not named get_*: the web store treats get_* as reads to cache.
CREATE FUNCTION public.till_status(p_device_id uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_tenant uuid := public.current_tenant_id();
  v_plan   text;
  v_dev    public._shop_devices;
  v_bp     record;
  v_user   record;
BEGIN
  IF v_tenant IS NULL OR auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Access denied' USING ERRCODE = 'insufficient_privilege';
  END IF;
  v_plan := public.get_my_effective_plan();
  SELECT * INTO v_dev FROM public._shop_devices WHERE tenant_id = v_tenant AND device_id = p_device_id;
  SELECT upper(COALESCE(tax_mode, 'EXCLUSIVE')) AS tax_mode, COALESCE(block_negative_stock, false) AS block_negative_stock,
         gst_registration_type, state_code
    INTO v_bp FROM public.business_profile WHERE tenant_id = v_tenant LIMIT 1;
  SELECT id, name, roles INTO v_user FROM public.users WHERE id = (auth.uid())::text;
  RETURN jsonb_build_object(
    'server_time', now(),
    'tenant_id', v_tenant,
    'user', jsonb_build_object('id', v_user.id, 'name', v_user.name, 'roles', to_jsonb(v_user.roles),
                               'is_owner', COALESCE(v_user.roles @> ARRAY['OWNER']::text[], false),
                               'can_review', public.till_can_review()),
    'plan', v_plan,
    -- web authGuard.graceDaysFor / phone offline_allowance.dart: 30 days for
    -- plans with offline_30_days (GROWTH, PRO, ENTERPRISE; a trial counts as
    -- PRO here), else 7.
    'offline_days', CASE WHEN v_plan IN ('GROWTH', 'PRO', 'ENTERPRISE') THEN 30 ELSE 7 END,
    'offline_banner_after_hours', 24,
    'clock_back_limit_hours', 6,
    'clock_warn_minutes', 10,
    'sale_time_window', jsonb_build_object('past_days', 60, 'future_minutes', 10),
    'shop', jsonb_build_object('tax_mode', COALESCE(v_bp.tax_mode, 'EXCLUSIVE'),
                               'block_negative_stock', COALESCE(v_bp.block_negative_stock, false),
                               'gst_registration_type', v_bp.gst_registration_type, 'state_code', v_bp.state_code),
    'device', CASE WHEN v_dev.device_id IS NULL THEN NULL ELSE jsonb_build_object(
      'device_id', v_dev.device_id, 'kind', v_dev.kind, 'prefix', v_dev.prefix, 'label', v_dev.label,
      'series', COALESCE((SELECT jsonb_agg(jsonb_build_object('fy', right(c.fy, 5), 'highest', c.last_number) ORDER BY c.fy)
                            FROM public.invoice_counters c
                           WHERE c.tenant_id = v_tenant AND c.series = 'BILL:' || v_dev.prefix), '[]'::jsonb),
      'refused_open', (SELECT count(*) FROM public.till_bill_exceptions
                        WHERE tenant_id = v_tenant AND device_id = v_dev.device_id AND kind = 'REFUSED' AND status = 'OPEN'),
      'key_versions', (SELECT count(*) FROM public._till_key_escrow
                        WHERE tenant_id = v_tenant AND device_id = v_dev.device_id AND revoked_at IS NULL)) END);
END
$function$;

DO $g$
DECLARE f text;
BEGIN
  FOREACH f IN ARRAY ARRAY['till_shift_open(jsonb)', 'till_shift_close(jsonb)', 'till_register(uuid, text)',
                           'till_key_deposit(uuid, text, integer, text)', 'till_key_fetch(uuid)', 'till_key_revoke(uuid, integer)',
                           'till_key_log_list()', 'till_status(uuid)'] LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION public.%s FROM PUBLIC, anon', f);
    EXECUTE format('GRANT EXECUTE ON FUNCTION public.%s TO authenticated, service_role', f);
  END LOOP;
END
$g$;

DO $chk$
BEGIN
  IF EXISTS (SELECT 1 FROM public.shop_backup_tables()
              WHERE table_name IN ('till_shift_sessions', '_till_key_escrow', '_till_key_escrow_log')) THEN
    RAISE EXCEPTION 'till tables must not be part of a shop backup';
  END IF;
END $chk$;

NOTIFY pgrst, 'reload schema';
