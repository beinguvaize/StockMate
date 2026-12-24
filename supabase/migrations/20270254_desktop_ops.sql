-- Desktop writes that are safe to send twice: the common part (step A)
-- ============================================================================
--
-- The desktop app works offline for days and sends its work later. An answer
-- can be lost on the way, so the same piece of work can arrive twice. This is
-- the one door for that work. Contract: docs/desktop-server-contract.md.
--
-- WHAT THIS ADDS (nothing that web, phone or the till calls changes)
--   1. desktop_ops: one row per piece of work that was DONE, keyed by shop and
--      the id the PC gave it, with a fingerprint of what was sent and the
--      answer given. It is written in the same transaction as the work, so
--      either both exist or neither does.
--   2. desktop_send(p_op jsonb): checks the envelope, answers a repeat with the
--      first answer, runs the work, keeps a refusal on the owner's list. The
--      work itself is a function _desktop_do_<kind>(p_ctx, p_body). NONE EXISTS
--      YET: after this file every call answers DESKTOP_KIND_UNKNOWN. Each later
--      step adds its own.
--   3. till_bill_exceptions (the owner's list): `op` and `kind` were two fixed
--      lists of words. They become a word pattern, so a later step does not
--      have to rebuild the checks. Only server functions write this table.
--
-- Backups: desktop_ops is left OUT on purpose (shop_backup_excluded), as
-- till_sales and processed_ops are. A restore refuses a backup that lacks a
-- shop table, so putting it in would make every backup made so far impossible
-- to restore. The owner's list is already out and stays out. What follows from
-- that is handled in desktop_send: see RESTORED_SINCE.
--
-- No trigger is added, so there is nothing for app.restoring to guard. No
-- column is added to any existing table. No existing signature changes.

SET LOCAL lock_timeout = '10s';

DO $chk$
BEGIN
  IF to_regclass('public.desktop_ops') IS NOT NULL THEN
    RAISE EXCEPTION 'desktop_ops already exists: this migration has run';
  END IF;
END
$chk$;

-- ── 1. what was done ────────────────────────────────────────────────────────
CREATE TABLE public.desktop_ops (
  tenant_id    uuid        NOT NULL REFERENCES public.tenants(id) ON DELETE CASCADE,
  op_id        text        NOT NULL,
  kind         text        NOT NULL,
  request_hash text        NOT NULL,              -- of kind, staff, time and body
  device_id    uuid        NOT NULL,
  made_by      text        NOT NULL,              -- the login that sent it (auth.uid)
  staff_id     text,                              -- who did it at the PC, by PIN
  client_at    timestamptz NOT NULL,              -- when, by the PC's clock
  offline      boolean     NOT NULL,
  ref_id       text,                              -- the document or record it made
  reply        jsonb       NOT NULL,
  done_at      timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (tenant_id, op_id)
);
COMMENT ON TABLE public.desktop_ops IS
  'Work the desktop app sent and the server did, with the answer given, so a repeat is answered and not done again. Written only by desktop_send. Not in shop backups.';
ALTER TABLE public.desktop_ops ENABLE ROW LEVEL SECURITY;  -- no policy: no login reads or writes it
REVOKE ALL ON public.desktop_ops FROM PUBLIC, anon, authenticated;

-- ── 2. the owner's list takes the new kinds of work ─────────────────────────
ALTER TABLE public.till_bill_exceptions
  DROP CONSTRAINT till_bill_exceptions_op_check,
  DROP CONSTRAINT till_bill_exceptions_kind_check,
  ADD CONSTRAINT till_bill_exceptions_op_check   CHECK (op   ~ '^[A-Z][A-Z_]{2,39}$'),
  ADD CONSTRAINT till_bill_exceptions_kind_check CHECK (kind ~ '^[A-Z][A-Z_]{2,39}$');

-- ── 3. the one door ─────────────────────────────────────────────────────────
-- A _desktop_do_<kind>(p_ctx jsonb, p_body jsonb) RETURNS jsonb:
--   * takes the shop and people from p_ctx, never from p_body;
--   * raises 'CODE_IN_CAPITALS: words' to refuse;
--   * returns { ref_id, number, data, flags: [{ kind, message, detail }] };
--   * is not callable by any login (REVOKE in its own migration).
CREATE FUNCTION public.desktop_send(p_op jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  c_uuid   constant text := '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$';
  v_uid    text := (auth.uid())::text;
  v_tenant uuid := public.current_tenant_id();
  v_id     text;
  v_kind   text;
  v_body   jsonb;
  v_device uuid;
  v_prefix text;
  v_staff  text;
  v_staff_ok boolean;
  v_at     timestamptz;
  v_kept   boolean;
  v_offline boolean;
  v_do     regprocedure;
  v_hash   text;
  v_ref    text;   -- this work's name on the owner's list
  v_prev   public.desktop_ops;
  v_ctx    jsonb;
  v_res    jsonb;
  v_flags  jsonb := '[]'::jsonb;
  v_about  jsonb;
  v_out    jsonb;
  f        jsonb;
  v_state  text;
  v_err    text;
  v_code   text;
  v_exc    uuid;
BEGIN
  IF v_uid IS NULL OR v_tenant IS NULL THEN
    RAISE EXCEPTION 'Access denied' USING ERRCODE = 'insufficient_privilege';
  END IF;

  -- ── the envelope. A bad one is a fault in the app, not a refusal ──
  IF jsonb_typeof(p_op) IS DISTINCT FROM 'object' THEN
    RAISE EXCEPTION 'DESKTOP_OP_INVALID: the call must be a JSON object' USING ERRCODE = 'invalid_parameter_value';
  END IF;
  IF octet_length(p_op::text) > 1000000 THEN
    RAISE EXCEPTION 'DESKTOP_OP_INVALID: more than 1 MB in one call' USING ERRCODE = 'invalid_parameter_value';
  END IF;
  v_id := p_op ->> 'op_id';
  IF v_id IS NULL OR v_id !~ '^[A-Za-z0-9][A-Za-z0-9_-]{7,63}$' THEN
    RAISE EXCEPTION 'DESKTOP_OP_INVALID: op_id must be 8 to 64 letters, digits, - or _' USING ERRCODE = 'invalid_parameter_value';
  END IF;
  v_kind := p_op ->> 'kind';
  IF v_kind IS NULL OR v_kind !~ '^[A-Z][A-Z_]{2,39}$' THEN
    RAISE EXCEPTION 'DESKTOP_OP_INVALID: kind must be a word in capitals' USING ERRCODE = 'invalid_parameter_value';
  END IF;
  IF COALESCE(p_op ->> 'device_id', '') !~* c_uuid THEN
    RAISE EXCEPTION 'DESKTOP_OP_INVALID: device_id must be this PC''s device id' USING ERRCODE = 'invalid_parameter_value';
  END IF;
  v_device := (p_op ->> 'device_id')::uuid;
  IF COALESCE(p_op ->> 'client_at', '') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}[T ][0-9]{2}:[0-9]{2}(:[0-9]{2}([.][0-9]+)?)?(Z|[+-][0-9]{2}:?[0-9]{2})$' THEN
    RAISE EXCEPTION 'DESKTOP_OP_INVALID: client_at must be an ISO date and time with its offset' USING ERRCODE = 'invalid_parameter_value';
  END IF;
  v_at := (p_op ->> 'client_at')::timestamptz;
  IF jsonb_typeof(p_op -> 'offline') IS DISTINCT FROM 'boolean' THEN
    RAISE EXCEPTION 'DESKTOP_OP_INVALID: offline must be true or false' USING ERRCODE = 'invalid_parameter_value';
  END IF;
  v_offline := (p_op ->> 'offline')::boolean;
  v_body := p_op -> 'body';
  IF jsonb_typeof(v_body) IS DISTINCT FROM 'object' THEN
    RAISE EXCEPTION 'DESKTOP_OP_INVALID: body must be a JSON object' USING ERRCODE = 'invalid_parameter_value';
  END IF;
  v_staff := NULLIF(p_op ->> 'staff_id', '');
  -- A newer app than this server: the app keeps the work and sends it later.
  v_do := to_regprocedure(format('public.%I(jsonb,jsonb)', '_desktop_do_' || lower(v_kind)));
  IF v_do IS NULL THEN
    RAISE EXCEPTION 'DESKTOP_KIND_UNKNOWN: this server does not take % yet', v_kind USING ERRCODE = 'feature_not_supported';
  END IF;

  v_about := jsonb_build_object('made_by', v_uid, 'staff_id', v_staff, 'client_at', v_at, 'offline', v_offline);
  -- jsonb text is canonical (key order, spacing)
  v_hash := md5(jsonb_build_object('kind', v_kind, 'staff_id', v_staff, 'client_at', v_at, 'body', v_body)::text);

  -- Two copies arriving together: the second waits here, then finds the first.
  PERFORM pg_advisory_xact_lock(hashtextextended('desktop_op:' || v_tenant || ':' || v_id, 0));

  -- The list has one row per id: another PC's row with this id is not touched.
  v_ref := v_id || CASE WHEN EXISTS (
    SELECT 1 FROM public.till_bill_exceptions
     WHERE tenant_id = v_tenant AND op = v_kind AND ref_id = v_id AND device_id IS DISTINCT FROM v_device)
    THEN '@' || v_device ELSE '' END;

  -- ── a repeat ──
  SELECT * INTO v_prev FROM public.desktop_ops WHERE tenant_id = v_tenant AND op_id = v_id;
  IF FOUND THEN
    IF v_prev.device_id <> v_device THEN
      -- Another PC's work. This PC is never given its answer, whatever the content.
      v_err := 'OP_ID_OTHER_PC: another PC of this shop already used this id; this work was not done';
      v_exc := public._till_flag(v_tenant, v_kind, v_ref, NULL, v_device, NULL, 'REFUSED', 'OP_ID_OTHER_PC', v_err,
        v_about || jsonb_build_object('other_device', v_prev.device_id, 'other_ref_id', v_prev.ref_id, 'other_kind', v_prev.kind), p_op);
      RETURN jsonb_build_object('ok', false, 'refused', true, 'op_id', v_id, 'kind', v_kind, 'code', 'OP_ID_OTHER_PC',
        'message', v_err, 'exception_id', v_exc, 'server_time', now());
    END IF;
    IF v_prev.request_hash <> v_hash THEN
      PERFORM public._till_flag(v_tenant, v_kind, v_ref, NULL, v_device, v_prev.reply ->> 'number',
        'DUPLICATE_DIFFERS', 'DUPLICATE_DIFFERS',
        'Work with this id was already done; this copy differs and was not applied',
        v_about || jsonb_build_object('ref_id', v_prev.ref_id, 'done_kind', v_prev.kind), p_op);
    ELSIF EXISTS (SELECT 1 FROM public.restore_jobs
                   WHERE tenant_id = v_tenant AND status = 'APPLIED' AND applied_at > v_prev.done_at) THEN
      -- The shop was put back to a backup after this was done, and the PC never
      -- got the answer. It may or may not be in that backup: not done twice, not
      -- called done. The owner looks.
      v_exc := public._till_flag(v_tenant, v_kind, v_ref, NULL, v_device, v_prev.reply ->> 'number',
        'REFUSED', 'RESTORED_SINCE',
        'RESTORED_SINCE: this was done, then the shop was restored from a backup; check that it is still there',
        v_about || jsonb_build_object('ref_id', v_prev.ref_id, 'done_at', v_prev.done_at), p_op);
      RETURN jsonb_build_object('ok', false, 'refused', true, 'op_id', v_id, 'kind', v_kind, 'code', 'RESTORED_SINCE',
        'message', 'RESTORED_SINCE: this was done, then the shop was restored from a backup; check that it is still there',
        'ref_id', v_prev.ref_id, 'exception_id', v_exc, 'server_time', now());
    END IF;
    RETURN v_prev.reply || jsonb_build_object('duplicate', true, 'payload_differs', v_prev.request_hash <> v_hash,
                                              'server_time', now());
  END IF;

  BEGIN  -- one sub-transaction: a refusal undoes all of it
    SELECT d.prefix INTO v_prefix FROM public._shop_devices d
     WHERE d.tenant_id = v_tenant AND d.device_id = v_device AND d.kind = 'DESKTOP';
    IF v_prefix IS NULL THEN
      RAISE EXCEPTION 'DESKTOP_DEVICE_UNKNOWN: this PC is not registered to this shop (till_register first)'
        USING ERRCODE = 'invalid_parameter_value';
    END IF;

    IF v_staff IS NOT NULL THEN
      SELECT u.deleted_at IS NULL AND upper(regexp_replace(COALESCE(u.status, ''), '\s', '', 'g')) <> 'INACTIVE'
        INTO v_staff_ok FROM public.users u WHERE u.id = v_staff AND u.tenant_id = v_tenant;
      IF NOT FOUND THEN
        RAISE EXCEPTION 'DESKTOP_STAFF_UNKNOWN: staff % is not in this shop', v_staff USING ERRCODE = 'invalid_parameter_value';
      END IF;
      IF NOT v_staff_ok THEN
        v_flags := v_flags || jsonb_build_object('kind', 'STAFF_REMOVED',
          'message', 'Done at the PC by someone whose login is now switched off or removed');
      END IF;
    END IF;

    -- The same window as a till bill's time.
    v_kept := v_at <= now() + interval '10 minutes' AND v_at >= now() - interval '60 days';
    IF NOT v_kept THEN
      v_flags := v_flags || jsonb_build_object('kind', 'TIME_NOT_KEPT',
        'message', 'The PC''s time is more than 60 days old or more than 10 minutes ahead; timed when it arrived',
        'detail', jsonb_build_object('server_time', now()));
    END IF;

    v_ctx := jsonb_build_object(
      'tenant_id', v_tenant, 'op_id', v_id, 'device_id', v_device, 'prefix', v_prefix,
      'made_by', v_uid, 'staff_id', v_staff, 'offline', v_offline,
      'at', CASE WHEN v_kept THEN v_at ELSE now() END,
      'date', to_char(v_at AT TIME ZONE 'Asia/Kolkata', 'YYYY-MM-DD'));   -- the day on the PC, in India
    EXECUTE format('SELECT %s($1, $2)', v_do::regproc) INTO v_res USING v_ctx, v_body;
    v_flags := v_flags || COALESCE(v_res -> 'flags', '[]'::jsonb);

    FOR f IN SELECT x FROM jsonb_array_elements(v_flags) x LOOP
      PERFORM public._till_flag(v_tenant, v_kind, v_ref, NULL, v_device, v_res ->> 'number',
        f ->> 'kind', f ->> 'kind', f ->> 'message',
        v_about || jsonb_build_object('ref_id', v_res ->> 'ref_id') || COALESCE(f -> 'detail', '{}'::jsonb), NULL);
    END LOOP;
    -- It was refused before and is done now.
    UPDATE public.till_bill_exceptions
       SET status = 'RESOLVED', resolved_at = now(), resolved_by = v_uid, resolution_note = 'Accepted when sent again'
     WHERE tenant_id = v_tenant AND op = v_kind AND ref_id = v_ref AND kind = 'REFUSED' AND status = 'OPEN';

    v_out := jsonb_build_object('ok', true, 'duplicate', false, 'op_id', v_id, 'kind', v_kind,
      'ref_id', v_res -> 'ref_id', 'number', v_res -> 'number', 'data', v_res -> 'data',
      'flags', COALESCE((SELECT jsonb_agg(x -> 'kind') FROM jsonb_array_elements(v_flags) x), '[]'::jsonb));
    INSERT INTO public.desktop_ops
      (tenant_id, op_id, kind, request_hash, device_id, made_by, staff_id, client_at, offline, ref_id, reply)
    VALUES
      (v_tenant, v_id, v_kind, v_hash, v_device, v_uid, v_staff, v_at, v_offline, v_res ->> 'ref_id', v_out);
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE, v_err = MESSAGE_TEXT;
    IF public._till_retryable(v_state) THEN RAISE; END IF;   -- busy or cut off: the PC sends it again
    v_code := public._till_code(v_err, v_state, 'SERVER_REFUSED');
    v_exc := public._till_flag(v_tenant, v_kind, v_ref, NULL, v_device, NULL, 'REFUSED', v_code, v_err,
      v_about || jsonb_build_object('sqlstate', v_state), p_op);
    RETURN jsonb_build_object('ok', false, 'refused', true, 'op_id', v_id, 'kind', v_kind, 'code', v_code,
                              'message', v_err, 'exception_id', v_exc, 'server_time', now());
  END;
  RETURN v_out || jsonb_build_object('server_time', now());
END
$function$;
REVOKE ALL ON FUNCTION public.desktop_send(jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.desktop_send(jsonb) TO authenticated, service_role;

-- ── 4. out of shop backups (read the live list, add one name) ───────────────
DO $p$
DECLARE
  v_src text;
  v_old text := E'\n  ]::text[]';
  v_new text := E', ''desktop_ops''\n  ]::text[]';
BEGIN
  SELECT prosrc INTO v_src FROM pg_proc
   WHERE proname = 'shop_backup_excluded' AND pronamespace = 'public'::regnamespace;
  IF v_src IS NULL OR (length(v_src) - length(replace(v_src, v_old, ''))) / length(v_old) <> 1 THEN
    RAISE EXCEPTION 'anchor not found exactly once in shop_backup_excluded';
  END IF;
  EXECUTE format($f$CREATE OR REPLACE FUNCTION public.shop_backup_excluded()
RETURNS text[] LANGUAGE sql IMMUTABLE AS %L$f$, replace(v_src, v_old, v_new));
END $p$;

DO $chk$
BEGIN
  IF EXISTS (SELECT 1 FROM public.shop_backup_tables() WHERE table_name = 'desktop_ops') THEN
    RAISE EXCEPTION 'desktop_ops must not be part of a shop backup';
  END IF;
END $chk$;

NOTIFY pgrst, 'reload schema';
