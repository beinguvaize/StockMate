-- Till sales: the server side of the Rust till (decisions 1, 3, 5, 6, 8, 9)
-- ============================================================================
--
-- Design: rust-desktop-plan/till-offline-design.html (owner approved all ten
-- recommendations, 12 Dec 2026). Contract the till is written against:
-- docs/till-server-contract.md.
--
-- WHAT THIS ADDS (nothing that web or phone call changes behaviour)
--   1. till_bill_totals(lines, bill_discount, tax_mode): the bill's money,
--      worked out by the server from the prices ON THE BILL (never today's
--      price list). Same formula as the web POS (src/pages/sales/lib/
--      posTotals.js + lib/orderDiscount.js) but in exact numeric with
--      Postgres ROUND (half away from zero at the paisa), decision 6.
--   2. till_sales: one row per till bill (device, bill number, offline flag,
--      the bill as sent and its hash, the till's own total next to the
--      server's, the tender as given, the flags raised).
--   3. till_bill_exceptions: every flag (accepted, needs a look) and every
--      refusal (kept with the bill the till sent). Nothing is dropped.
--   4. till_process_sale(p_bill jsonb): the till's sale call. Idempotent by
--      sale id with an EXPLICIT {duplicate:true}. Calls process_sale for the
--      actual posting, so stock, FIFO cost, ledger, GL and the invoice pair
--      are exactly what a web sale of the same bill writes.
--   5. till_void_sale / till_process_return: thin wrappers over void_sale and
--      process_sales_return that answer {duplicate:true} on a repeat and
--      record a refusal instead of losing it.
--   6. till_exceptions_list / till_exception_resolve: the owner's list (web
--      and phone screens are NOT built here).
--   7. process_sale: ONE shared change, by anchor, for decision 3. Its credit
--      limit and "stop sale below zero" refusals stand aside only when the
--      transaction-local setting app.till_offline_accept equals THIS sale's
--      id. Only till_process_sale sets it, only for a bill the till marks
--      offline, and only around its own process_sale call. PostgREST cannot
--      set app.* settings, so no web or phone call can reach the exemption;
--      with the setting unset every existing caller runs exactly as before
--      (proved by the existing SQL tests, run before and after).
--
-- Backups: till_sales and till_bill_exceptions carry tenant_id, so they are
-- added to shop_backup_excluded(). A backup that lacks a shop table is
-- refused by restore, so adding them to backups would make every backup
-- already made unrestorable. The sale rows themselves (sales, sale_items,
-- ...) are in backups as always; till_process_sale treats the sales row as
-- the truth, so a till_sales row left behind by a restore is simply
-- replaced when the bill arrives again.
--
-- No column is added to any existing table. No existing signature changes.

-- ── 0. guard: the process_sale this was written against ─────────────────────
DO $chk$
BEGIN
  IF (SELECT count(*) FROM pg_proc WHERE proname = 'process_sale' AND pronamespace = 'public'::regnamespace) <> 1 THEN
    RAISE EXCEPTION 'process_sale has more than one signature: resolve that first';
  END IF;
  IF to_regclass('public.till_sales') IS NOT NULL OR to_regclass('public.till_bill_exceptions') IS NOT NULL THEN
    RAISE EXCEPTION 'till_sales or till_bill_exceptions already exists: this migration has run';
  END IF;
END
$chk$;

-- ── 1. process_sale: the offline exemption (decision 3) ─────────────────────
DO $p$
DECLARE
  v_sig  regprocedure := to_regprocedure('public.process_sale(text,text,jsonb,numeric,text,text,text,uuid,uuid,text,uuid,text,text,numeric,numeric,timestamp with time zone,text,text,boolean)');
  v_def  text;
  v_a1   text := E'    IF COALESCE(v_credit_limit, 0) > 0\n       AND COALESCE(v_client_owes, 0) + v_outstanding > v_credit_limit THEN';
  v_b1   text := E'    IF COALESCE(v_credit_limit, 0) > 0\n       AND COALESCE(v_client_owes, 0) + v_outstanding > v_credit_limit\n       -- till_sales (20270184): an offline till bill is accepted and flagged\n       -- by till_process_sale; only it sets this, for this sale id only.\n       AND NOT COALESCE(NULLIF(current_setting(''app.till_offline_accept'', true), '''') = p_id, false) THEN';
  v_a2   text := E'  IF v_fulfillment_status = ''FULFILLED''\n     AND COALESCE((SELECT bp.block_negative_stock';
  v_b2   text := E'  IF v_fulfillment_status = ''FULFILLED''\n     -- till_sales (20270184): see the credit limit above.\n     AND NOT COALESCE(NULLIF(current_setting(''app.till_offline_accept'', true), '''') = p_id, false)\n     AND COALESCE((SELECT bp.block_negative_stock';
  n      int;
BEGIN
  IF v_sig IS NULL THEN RAISE EXCEPTION 'process_sale (19 arguments) is missing'; END IF;
  v_def := pg_get_functiondef(v_sig);
  IF md5(v_def) <> 'b0159ea95541e824befad7de61d9181a' THEN
    RAISE EXCEPTION 'process_sale is not the body this was written against (md5 %): re-read it before applying', md5(v_def);
  END IF;
  n := (length(v_def) - length(replace(v_def, v_a1, ''))) / length(v_a1);
  IF n <> 1 THEN RAISE EXCEPTION 'process_sale credit anchor found % times', n; END IF;
  n := (length(v_def) - length(replace(v_def, v_a2, ''))) / length(v_a2);
  IF n <> 1 THEN RAISE EXCEPTION 'process_sale stock anchor found % times', n; END IF;
  v_def := replace(replace(v_def, v_a1, v_b1), v_a2, v_b2);
  -- CREATE OR REPLACE, same signature: no new overload, grants kept.
  EXECUTE v_def;
  IF (SELECT count(*) FROM pg_proc WHERE proname = 'process_sale' AND pronamespace = 'public'::regnamespace) <> 1 THEN
    RAISE EXCEPTION 'process_sale overload left behind';
  END IF;
END
$p$;

-- ── 2. tables ───────────────────────────────────────────────────────────────
CREATE TABLE public.till_sales (
  sale_id        text        PRIMARY KEY,
  tenant_id      uuid        NOT NULL REFERENCES public.tenants(id) ON DELETE CASCADE,
  device_id      uuid        NOT NULL,
  bill_no        text        NOT NULL,
  offline        boolean     NOT NULL,
  billed_at      timestamptz NOT NULL,
  cashier_id     text,
  booked_by      text        NOT NULL,
  shift_id       uuid,
  payload        jsonb       NOT NULL,
  payload_hash   text        NOT NULL,
  client_total   numeric,
  server_total   numeric     NOT NULL,
  server_tax     numeric     NOT NULL,
  discount       numeric     NOT NULL,
  payments       jsonb       NOT NULL DEFAULT '[]'::jsonb,
  booked_method  text        NOT NULL,
  flags          text[]      NOT NULL DEFAULT '{}',
  created_at     timestamptz NOT NULL DEFAULT now(),
  updated_at     timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX till_sales_tenant_device ON public.till_sales (tenant_id, device_id, billed_at);
CREATE INDEX till_sales_tenant_shift  ON public.till_sales (tenant_id, shift_id) WHERE shift_id IS NOT NULL;

CREATE TABLE public.till_bill_exceptions (
  id              uuid        PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id       uuid        NOT NULL REFERENCES public.tenants(id) ON DELETE CASCADE,
  op              text        NOT NULL CHECK (op IN ('SALE','VOID','RETURN','SHIFT_OPEN','SHIFT_CLOSE')),
  ref_id          text        NOT NULL,
  sale_id         text,
  device_id       uuid,
  bill_no         text,
  kind            text        NOT NULL CHECK (kind IN (
                    'REFUSED',                    -- the server said no; payload = what the till sent
                    'STOCK_BELOW_ZERO',           -- accepted; sold more than the server's stock
                    'CREDIT_LIMIT_PASSED',        -- accepted offline; customer now owes more than the limit
                    'TOTAL_DIFFERS',              -- accepted; the till's total is not the server's
                    'TENDER_BOOKED_DIFFERENTLY',  -- accepted; the tender could not be booked exactly as given
                    'SALE_TIME_NOT_KEPT',         -- accepted; bill time outside the 60-day / 10-minute window
                    'DUPLICATE_DIFFERS',          -- a repeat of a saved id carried a different bill
                    'SHIFT_DIFFERENCE')),         -- a shift closed with counted <> expected
  code            text,
  message         text,
  detail          jsonb       NOT NULL DEFAULT '{}'::jsonb,
  payload         jsonb,
  status          text        NOT NULL DEFAULT 'OPEN' CHECK (status IN ('OPEN','RESOLVED')),
  attempts        integer     NOT NULL DEFAULT 1,
  first_at        timestamptz NOT NULL DEFAULT now(),
  last_at         timestamptz NOT NULL DEFAULT now(),
  resolved_at     timestamptz,
  resolved_by     text,
  resolution_note text,
  UNIQUE (tenant_id, op, ref_id, kind)
);
CREATE INDEX till_bill_exceptions_open ON public.till_bill_exceptions (tenant_id, status, last_at DESC);

-- Who may see and resolve till exceptions: the owner, a platform admin, or a
-- custom login allowed to edit sales. Same shape as can_edit_settings().
CREATE FUNCTION public.till_can_review()
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  SELECT COALESCE((
    SELECT CASE
      WHEN u.deleted_at IS NOT NULL OR COALESCE(u.status, 'ACTIVE') <> 'ACTIVE' THEN false
      WHEN u.roles @> ARRAY['GLOBAL_ADMIN']::text[] THEN true
      WHEN u.roles @> ARRAY['OWNER']::text[]        THEN true
      WHEN u.roles && ARRAY['STAFF','SALES','INVENTORY','DRIVER']::text[] THEN false
      ELSE COALESCE((u.permissions -> 'sales' ->> 'edit') = 'true', false)
    END
      FROM public.users u
     WHERE u.id = (auth.uid())::text
  ), false);
$function$;
REVOKE ALL ON FUNCTION public.till_can_review() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.till_can_review() TO authenticated, service_role;

ALTER TABLE public.till_sales           ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.till_bill_exceptions ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.till_sales, public.till_bill_exceptions FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.till_sales, public.till_bill_exceptions TO authenticated;
GRANT ALL ON public.till_sales, public.till_bill_exceptions TO service_role;
-- Read only; every write goes through the functions below.
CREATE POLICY till_sales_read ON public.till_sales FOR SELECT TO authenticated
  USING (tenant_id = public.current_tenant_id());
CREATE POLICY till_bill_exceptions_read ON public.till_bill_exceptions FOR SELECT TO authenticated
  USING (tenant_id = public.current_tenant_id() AND public.till_can_review());

-- ── 3. backups: both tables stay out (see the header) ───────────────────────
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
  IF position('''till_sales''' in v_src) = 0 THEN
    EXECUTE format($f$CREATE OR REPLACE FUNCTION public.shop_backup_excluded()
RETURNS text[] LANGUAGE sql IMMUTABLE AS %L$f$,
      replace(v_src, v_old, ', ''till_sales'', ''till_bill_exceptions''' || v_old));
  END IF;
END $p$;

-- ── 4. small helpers ────────────────────────────────────────────────────────
-- A JSON number, or a string holding a plain decimal, as numeric; else NULL.
CREATE FUNCTION public._till_num(p jsonb)
 RETURNS numeric
 LANGUAGE sql
 IMMUTABLE
AS $function$
  SELECT CASE
    WHEN jsonb_typeof(p) = 'number' THEN (p #>> '{}')::numeric
    WHEN jsonb_typeof(p) = 'string' AND (p #>> '{}') ~ '^-?[0-9]{1,15}(\.[0-9]{1,6})?$' THEN (p #>> '{}')::numeric
  END
$function$;
REVOKE ALL ON FUNCTION public._till_num(jsonb) FROM PUBLIC, anon, authenticated;

-- Record (or re-open, on a repeat) one exception row; returns its id.
CREATE FUNCTION public._till_flag(p_tenant uuid, p_op text, p_ref text, p_sale text, p_device uuid,
                                  p_bill_no text, p_kind text, p_code text, p_message text,
                                  p_detail jsonb, p_payload jsonb)
 RETURNS uuid
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  INSERT INTO public.till_bill_exceptions
    (tenant_id, op, ref_id, sale_id, device_id, bill_no, kind, code, message, detail, payload)
  VALUES (p_tenant, p_op, p_ref, p_sale, p_device, p_bill_no, p_kind, p_code, left(p_message, 2000),
          COALESCE(p_detail, '{}'::jsonb), p_payload)
  ON CONFLICT (tenant_id, op, ref_id, kind) DO UPDATE
     SET attempts = public.till_bill_exceptions.attempts + 1,
         last_at = now(),
         code = EXCLUDED.code,
         message = EXCLUDED.message,
         detail = EXCLUDED.detail,
         payload = COALESCE(EXCLUDED.payload, public.till_bill_exceptions.payload),
         device_id = COALESCE(EXCLUDED.device_id, public.till_bill_exceptions.device_id),
         bill_no = COALESCE(EXCLUDED.bill_no, public.till_bill_exceptions.bill_no),
         status = 'OPEN', resolved_at = NULL, resolved_by = NULL, resolution_note = NULL
  RETURNING id
$function$;
REVOKE ALL ON FUNCTION public._till_flag(uuid, text, text, text, uuid, text, text, text, text, jsonb, jsonb) FROM PUBLIC, anon, authenticated;

-- Is this error a passing condition (the till should simply send again) rather
-- than a refusal of the bill? Serialization / deadlock / lock / resources /
-- connection / cancel.
CREATE FUNCTION public._till_retryable(p_sqlstate text)
 RETURNS boolean
 LANGUAGE sql
 IMMUTABLE
AS $function$
  SELECT p_sqlstate ~ '^(40|53|57|08)' OR p_sqlstate = '55P03'
$function$;
REVOKE ALL ON FUNCTION public._till_retryable(text) FROM PUBLIC, anon, authenticated;

-- 'CODE: message' -> 'CODE'; anything else -> p_default.
CREATE FUNCTION public._till_code(p_message text, p_sqlstate text, p_default text)
 RETURNS text
 LANGUAGE sql
 IMMUTABLE
AS $function$
  SELECT COALESCE(
    substring(p_message from '^([A-Z][A-Z0-9_]{2,}):'),
    CASE WHEN p_sqlstate = '23505' AND p_message LIKE '%sales_bill_no_unique%' THEN 'BILL_NO_TAKEN' END,
    CASE WHEN p_message = 'Access denied' THEN 'ACCESS_DENIED' END,
    p_default)
$function$;
REVOKE ALL ON FUNCTION public._till_code(text, text, text) FROM PUBLIC, anon, authenticated;

-- ── 5. the bill's money (decisions 5 and 6) ─────────────────────────────────
-- p_lines: [{qty, unit_price, gst_rate, line_discount}] (numbers or numeric
-- strings). Per line the rate on the bill is unit_price, or, with a line
-- discount, ROUND(unit_price - line_discount / qty, 4). Line value =
-- qty x rate, exact.
--   EXCLUSIVE  bill discount d = min(max(ROUND(discount,2),0), ROUND(subtotal,2)),
--              split over the lines by value (each share ROUND(.,2), the last
--              line takes the remainder); GST = sum (value - share) x rate%;
--              total = ROUND(subtotal - d + GST, 2).
--   INCLUSIVE  same split; GST taken out of (value - share);
--              total = ROUND(subtotal - d, 2).
--   NONE       d = min(max(ROUND(discount,2),0), subtotal), no GST;
--              total = ROUND(subtotal - d, 2).
-- ROUND on numeric is half away from zero. Same formula as the web POS; the
-- web differs only where its float arithmetic rounds an exact x.xx5 down.
CREATE FUNCTION public.till_bill_totals(p_lines jsonb, p_bill_discount numeric DEFAULT 0, p_tax_mode text DEFAULT 'EXCLUSIVE')
 RETURNS jsonb
 LANGUAGE plpgsql
 IMMUTABLE
 SET search_path TO 'public'
AS $function$
DECLARE
  v_mode  text := upper(COALESCE(NULLIF(trim(p_tax_mode), ''), 'EXCLUSIVE'));
  n       int;
  i       int;
  e       jsonb;
  q       numeric; p numeric; ld numeric; g numeric;
  r       numeric[] := '{}';
  v       numeric[] := '{}';
  gr      numeric[] := '{}';
  s       numeric[] := '{}';
  t       numeric[] := '{}';
  v_sub   numeric := 0;
  d       numeric := 0;
  v_oth   numeric := 0;
  v_tax   numeric := 0;
  v_total numeric;
  v_out   jsonb := '[]'::jsonb;
BEGIN
  IF v_mode NOT IN ('EXCLUSIVE', 'INCLUSIVE', 'NONE') THEN v_mode := 'EXCLUSIVE'; END IF;
  IF jsonb_typeof(p_lines) IS DISTINCT FROM 'array' OR jsonb_array_length(p_lines) = 0 THEN
    RAISE EXCEPTION 'TILL_BILL_INVALID: a bill needs at least one line' USING ERRCODE = 'invalid_parameter_value';
  END IF;
  n := jsonb_array_length(p_lines);
  FOR i IN 1..n LOOP
    e  := p_lines -> (i - 1);
    q  := public._till_num(e -> 'qty');
    p  := public._till_num(e -> 'unit_price');
    ld := COALESCE(public._till_num(e -> 'line_discount'), 0);
    g  := COALESCE(public._till_num(e -> 'gst_rate'), 0);
    IF q IS NULL OR q <= 0 OR p IS NULL OR p < 0 OR ld < 0 OR ld > q * p OR g < 0 OR g > 100 THEN
      RAISE EXCEPTION 'TILL_BILL_INVALID: line % has a bad quantity, price, discount or GST rate', i
        USING ERRCODE = 'invalid_parameter_value';
    END IF;
    r[i]  := CASE WHEN ld = 0 THEN p ELSE ROUND(p - ld / q, 4) END;
    v[i]  := q * r[i];
    gr[i] := g;
    v_sub := v_sub + v[i];
  END LOOP;

  IF v_mode = 'NONE' THEN
    d := LEAST(GREATEST(ROUND(COALESCE(p_bill_discount, 0), 2), 0), v_sub);
    FOR i IN 1..n LOOP s[i] := 0; t[i] := 0; END LOOP;
    v_total := ROUND(v_sub - d, 2);
  ELSE
    d := LEAST(GREATEST(ROUND(COALESCE(p_bill_discount, 0), 2), 0), ROUND(v_sub, 2));
    IF d <= 0 OR v_sub <= 0 THEN d := 0; END IF;
    FOR i IN 1..n LOOP
      IF d = 0 THEN s[i] := 0;
      ELSIF i < n THEN s[i] := ROUND(d * v[i] / v_sub, 2); v_oth := v_oth + s[i];
      ELSE s[i] := d - v_oth;
      END IF;
    END LOOP;
    FOR i IN 1..n LOOP
      t[i] := CASE WHEN gr[i] <= 0 THEN 0
                   WHEN v_mode = 'INCLUSIVE' THEN (v[i] - s[i]) - (v[i] - s[i]) / (1 + gr[i] / 100.0)
                   ELSE (v[i] - s[i]) * (gr[i] / 100.0) END;
      v_tax := v_tax + t[i];
    END LOOP;
    v_total := CASE WHEN v_mode = 'INCLUSIVE' THEN ROUND(v_sub - d, 2)
                    ELSE ROUND(v_sub - d + v_tax, 2) END;
  END IF;

  FOR i IN 1..n LOOP
    v_out := v_out || jsonb_build_object('rate', r[i], 'value', v[i], 'discount_share', s[i], 'gst', ROUND(t[i], 2));
  END LOOP;
  RETURN jsonb_build_object(
    'tax_mode', v_mode,
    'subtotal', ROUND(v_sub, 2),
    'discount', d,
    'taxable', CASE WHEN v_mode = 'INCLUSIVE' THEN ROUND(v_sub - d - v_tax, 2) ELSE ROUND(v_sub - d, 2) END,
    'gst', ROUND(v_tax, 2),
    'total', v_total,
    'gst_after_discount', v_mode <> 'NONE',
    'lines', v_out);
END
$function$;
REVOKE ALL ON FUNCTION public.till_bill_totals(jsonb, numeric, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.till_bill_totals(jsonb, numeric, text) TO authenticated, service_role;

-- ── 6. the till's sale call ─────────────────────────────────────────────────
CREATE FUNCTION public.till_process_sale(p_bill jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_uid       text := (auth.uid())::text;
  v_tenant    uuid := public.current_tenant_id();
  v_sale_id   text;
  v_hash      text;
  v_sale      record;
  v_prev      public.till_sales;
  v_device    uuid;
  v_prefix    text;
  v_bill_no   text;
  v_billed_at timestamptz;
  v_date      text;
  v_kept      boolean;
  v_offline   boolean;
  v_customer  text;
  v_cashier   text;
  v_booked    text;
  v_shift     uuid;
  v_location  uuid;
  v_loc_eff   uuid;
  v_mode      text;
  v_block     boolean;
  v_lines     jsonb := '[]'::jsonb;
  v_items     jsonb := '[]'::jsonb;
  v_tot       jsonb;
  v_total     numeric;
  v_paid      numeric := 0;
  v_method    text;
  v_by_method jsonb := '{}'::jsonb;
  v_nmethods  int;
  v_payments  jsonb := '[]'::jsonb;
  v_client_total numeric;
  v_tendered  numeric;
  v_outstanding numeric;
  v_limit     numeric;
  v_owes      numeric;
  v_short     jsonb;
  v_flags     jsonb := '[]'::jsonb;
  v_kinds     text[] := '{}';
  f           jsonb;
  e           jsonb;
  i           int;
  v_pid       text;
  v_prod      record;
  v_q         numeric;
  v_state     text;
  v_err       text;
  v_code      text;
  v_exc       uuid;
  v_out       jsonb;
  v_taken     boolean;
  v_has_credit boolean := false;
BEGIN
  IF v_uid IS NULL OR v_tenant IS NULL THEN
    RAISE EXCEPTION 'Access denied' USING ERRCODE = 'insufficient_privilege';
  END IF;
  IF jsonb_typeof(p_bill) IS DISTINCT FROM 'object' THEN
    RAISE EXCEPTION 'TILL_BILL_INVALID: the bill must be a JSON object' USING ERRCODE = 'invalid_parameter_value';
  END IF;
  v_sale_id := p_bill ->> 'sale_id';
  IF v_sale_id IS NULL OR v_sale_id !~ '^[A-Za-z0-9][A-Za-z0-9_-]{7,63}$' THEN
    -- Without a usable id there is nothing to key a refusal on: a plain error.
    RAISE EXCEPTION 'TILL_BILL_INVALID: sale_id must be 8 to 64 letters, digits, - or _'
      USING ERRCODE = 'invalid_parameter_value';
  END IF;
  -- Two copies of one bill arriving together: the second waits, then finds the first.
  PERFORM pg_advisory_xact_lock(hashtextextended('till_sale:' || v_sale_id, 0));
  v_hash := md5(p_bill::text);   -- jsonb text is canonical (key order, spacing)

  -- ── a repeat: the server already has this bill ──
  SELECT s.id, s.tenant_id, s.bill_no, s."totalAmount" AS total, s."paidAmount" AS paid,
         s."paymentStatus" AS status, s."paymentMethod" AS method, s.voided_at
    INTO v_sale FROM public.sales s WHERE s.id = v_sale_id;
  v_taken := FOUND;
  IF v_taken AND v_sale.tenant_id = v_tenant THEN
    SELECT * INTO v_prev FROM public.till_sales WHERE sale_id = v_sale_id AND tenant_id = v_tenant;
    IF FOUND AND v_prev.payload_hash <> v_hash THEN
      PERFORM public._till_flag(v_tenant, 'SALE', v_sale_id, v_sale_id, v_prev.device_id, v_prev.bill_no,
        'DUPLICATE_DIFFERS', 'DUPLICATE_DIFFERS',
        'A bill with this id was already saved; this copy differs and was not applied',
        jsonb_build_object('saved_hash', v_prev.payload_hash, 'sent_hash', v_hash), p_bill);
    END IF;
    RETURN jsonb_build_object(
      'ok', true, 'duplicate', true, 'sale_id', v_sale_id, 'bill_no', v_sale.bill_no,
      'total', v_sale.total, 'paid', v_sale.paid, 'status', v_sale.status,
      'payment_method', v_sale.method, 'voided', v_sale.voided_at IS NOT NULL,
      'payload_differs', COALESCE(v_prev.payload_hash <> v_hash, false),
      'flags', COALESCE(to_jsonb(v_prev.flags), '[]'::jsonb),
      'server_time', now());
  END IF;

  BEGIN  -- everything below is one sub-transaction: a refusal undoes all of it
    IF v_taken THEN   -- the id is another shop's bill
      RAISE EXCEPTION 'TILL_SALE_ID_TAKEN: this sale id is already used; make a new id' USING ERRCODE = 'unique_violation';
    END IF;

    -- ── the till and its series ──
    IF COALESCE(p_bill ->> 'device_id', '') !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
      RAISE EXCEPTION 'TILL_BILL_INVALID: device_id must be the till''s device id' USING ERRCODE = 'invalid_parameter_value';
    END IF;
    v_device := (p_bill ->> 'device_id')::uuid;
    SELECT d.prefix INTO v_prefix FROM public._shop_devices d
     WHERE d.tenant_id = v_tenant AND d.device_id = v_device AND d.kind = 'DESKTOP';
    IF v_prefix IS NULL THEN
      RAISE EXCEPTION 'TILL_DEVICE_UNKNOWN: this till is not registered to this shop (till_register first)'
        USING ERRCODE = 'invalid_parameter_value';
    END IF;
    v_bill_no := p_bill ->> 'bill_no';
    IF v_bill_no IS NULL OR left(v_bill_no, length(v_prefix) + 1) <> v_prefix || '/' THEN
      RAISE EXCEPTION 'TILL_BILL_SERIES_MISMATCH: bill % is not in this till''s series %', COALESCE(v_bill_no, '(none)'), v_prefix
        USING ERRCODE = 'invalid_parameter_value';
    END IF;

    -- ── when, and online or not ──
    IF COALESCE(p_bill ->> 'billed_at', '') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}[T ][0-9]{2}:[0-9]{2}' THEN
      RAISE EXCEPTION 'TILL_BILL_INVALID: billed_at must be an ISO date and time with its offset'
        USING ERRCODE = 'invalid_parameter_value';
    END IF;
    v_billed_at := (p_bill ->> 'billed_at')::timestamptz;
    -- The bill's own date in India: the day it is booked on and the year in its number.
    v_date := to_char(v_billed_at AT TIME ZONE 'Asia/Kolkata', 'YYYY-MM-DD');
    -- process_sale keeps sold_at only inside this window (unchanged, on purpose).
    v_kept := v_billed_at <= now() + interval '10 minutes' AND v_billed_at >= now() - interval '60 days';
    IF p_bill ? 'offline' AND jsonb_typeof(p_bill -> 'offline') NOT IN ('boolean', 'null') THEN
      RAISE EXCEPTION 'TILL_BILL_INVALID: offline must be true or false' USING ERRCODE = 'invalid_parameter_value';
    END IF;
    v_offline := COALESCE((p_bill ->> 'offline')::boolean, false);

    -- ── who ──
    v_customer := NULLIF(p_bill ->> 'customer_id', '');
    IF v_customer IS NOT NULL AND NOT EXISTS (
         SELECT 1 FROM public.clients WHERE id = v_customer AND tenant_id = v_tenant) THEN
      RAISE EXCEPTION 'TILL_CUSTOMER_UNKNOWN: customer % is not in this shop (send the customer before the bill)', v_customer
        USING ERRCODE = 'invalid_parameter_value';
    END IF;
    v_cashier := NULLIF(p_bill ->> 'cashier_id', '');
    -- The bill is booked by its cashier when that cashier is a login of this
    -- shop; otherwise by the signed-in till user (the raw id is kept).
    v_booked := CASE WHEN v_cashier ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
                      AND EXISTS (SELECT 1 FROM public.users WHERE id = lower(v_cashier) AND tenant_id = v_tenant)
                     THEN lower(v_cashier) ELSE v_uid END;
    IF COALESCE(p_bill ->> 'shift_id', '') <> '' THEN
      IF (p_bill ->> 'shift_id') !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
        RAISE EXCEPTION 'TILL_BILL_INVALID: shift_id must be a uuid' USING ERRCODE = 'invalid_parameter_value';
      END IF;
      v_shift := (p_bill ->> 'shift_id')::uuid;
    END IF;
    IF COALESCE(p_bill ->> 'location_id', '') <> '' THEN
      IF (p_bill ->> 'location_id') !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
         OR NOT EXISTS (SELECT 1 FROM public.inventory_locations
                         WHERE id = (p_bill ->> 'location_id')::uuid AND tenant_id = v_tenant) THEN
        RAISE EXCEPTION 'TILL_LOCATION_UNKNOWN: location % is not a stock location of this shop', p_bill ->> 'location_id'
          USING ERRCODE = 'invalid_parameter_value';
      END IF;
      v_location := (p_bill ->> 'location_id')::uuid;
    END IF;

    -- ── the lines, as billed ──
    IF jsonb_typeof(p_bill -> 'lines') IS DISTINCT FROM 'array'
       OR jsonb_array_length(p_bill -> 'lines') NOT BETWEEN 1 AND 500 THEN
      RAISE EXCEPTION 'TILL_BILL_INVALID: lines must hold 1 to 500 lines' USING ERRCODE = 'invalid_parameter_value';
    END IF;
    FOR e, i IN SELECT x.it, x.ord FROM jsonb_array_elements(p_bill -> 'lines') WITH ORDINALITY AS x(it, ord) LOOP
      v_pid := e ->> 'product_id';
      SELECT p.id, p.name, p.hsn_code INTO v_prod
        FROM public.products p WHERE p.id = v_pid AND p.tenant_id = v_tenant;   -- a deleted product is still a product
      IF NOT FOUND THEN
        RAISE EXCEPTION 'TILL_PRODUCT_UNKNOWN: line % names product % which this shop does not have', i, COALESCE(v_pid, '(none)')
          USING ERRCODE = 'invalid_parameter_value';
      END IF;
      v_lines := v_lines || jsonb_build_object(
        'qty', e -> 'qty', 'unit_price', e -> 'unit_price',
        'gst_rate', COALESCE(e -> 'gst_rate', '0'::jsonb), 'line_discount', COALESCE(e -> 'line_discount', '0'::jsonb));
    END LOOP;

    SELECT upper(COALESCE(bp.tax_mode, 'EXCLUSIVE')), COALESCE(bp.block_negative_stock, false)
      INTO v_mode, v_block
      FROM public.business_profile bp WHERE bp.tenant_id = v_tenant LIMIT 1;
    v_mode  := COALESCE(v_mode, 'EXCLUSIVE');
    v_block := COALESCE(v_block, false);
    IF p_bill ? 'bill_discount' AND public._till_num(p_bill -> 'bill_discount') IS NULL THEN
      RAISE EXCEPTION 'TILL_BILL_INVALID: bill_discount must be a number' USING ERRCODE = 'invalid_parameter_value';
    END IF;
    v_tot   := public.till_bill_totals(v_lines, COALESCE(public._till_num(p_bill -> 'bill_discount'), 0), v_mode);
    v_total := (v_tot ->> 'total')::numeric;

    -- process_sale's item shape, exactly as the web builds it, with the rate
    -- from the bill; a line discount also keeps the list price and discount.
    FOR e, i IN SELECT x.it, x.ord FROM jsonb_array_elements(p_bill -> 'lines') WITH ORDINALITY AS x(it, ord) LOOP
      SELECT p.name, p.hsn_code INTO v_prod FROM public.products p WHERE p.id = e ->> 'product_id' AND p.tenant_id = v_tenant;
      v_items := v_items || (jsonb_build_object(
          'id', e ->> 'product_id',
          -- trim_scale: 50.00 is stored as 50, as the web sends it
          'quantity', trim_scale(public._till_num(e -> 'qty')),
          'name', COALESCE(NULLIF(e ->> 'name', ''), v_prod.name),
          'rate', trim_scale((v_tot -> 'lines' -> (i - 1) ->> 'rate')::numeric),
          'taxRate', trim_scale(COALESCE(public._till_num(e -> 'gst_rate'), 0)),
          'cess', 0,
          'hsn', COALESCE(NULLIF(e ->> 'hsn', ''), v_prod.hsn_code))
        || CASE WHEN COALESCE(public._till_num(e -> 'line_discount'), 0) > 0
                THEN jsonb_build_object('listRate', public._till_num(e -> 'unit_price'),
                                        'lineDiscount', public._till_num(e -> 'line_discount'))
                ELSE '{}'::jsonb END);
    END LOOP;

    -- ── the tender ──
    IF p_bill ? 'payments' AND jsonb_typeof(p_bill -> 'payments') <> 'array' THEN
      RAISE EXCEPTION 'TILL_BILL_INVALID: payments must be a list' USING ERRCODE = 'invalid_parameter_value';
    END IF;
    FOR e IN SELECT x FROM jsonb_array_elements(COALESCE(p_bill -> 'payments', '[]'::jsonb)) x LOOP
      IF upper(COALESCE(e ->> 'method', '')) NOT IN ('CASH', 'UPI', 'CARD', 'BANK', 'CHEQUE', 'CREDIT')
         OR public._till_num(e -> 'amount') IS NULL OR public._till_num(e -> 'amount') < 0 THEN
        RAISE EXCEPTION 'TILL_BILL_INVALID: each payment needs a method (CASH, UPI, CARD, BANK, CHEQUE, CREDIT) and an amount of 0 or more'
          USING ERRCODE = 'invalid_parameter_value';
      END IF;
      v_payments := v_payments || jsonb_build_object('method', upper(e ->> 'method'), 'amount', ROUND(public._till_num(e -> 'amount'), 2));
      IF upper(e ->> 'method') = 'CREDIT' THEN v_has_credit := true; END IF;
      IF upper(e ->> 'method') <> 'CREDIT' AND public._till_num(e -> 'amount') > 0 THEN
        v_paid := v_paid + ROUND(public._till_num(e -> 'amount'), 2);
        v_by_method := v_by_method || jsonb_build_object(upper(e ->> 'method'),
          COALESCE((v_by_method ->> upper(e ->> 'method'))::numeric, 0) + ROUND(public._till_num(e -> 'amount'), 2));
      END IF;
    END LOOP;
    SELECT count(*) INTO v_nmethods FROM jsonb_object_keys(v_by_method);
    -- One method books as itself. Several: the largest (CASH first on a tie);
    -- the exact split stays on till_sales.payments and is flagged.
    SELECT k INTO v_method FROM jsonb_each_text(v_by_method) AS x(k, a)
     ORDER BY a::numeric DESC, (k = 'CASH') DESC, k LIMIT 1;
    IF v_method IS NULL THEN
      v_method := CASE WHEN v_total > 0 THEN 'CREDIT' ELSE 'CASH' END;
    END IF;
    v_outstanding := GREATEST(0, v_total - LEAST(v_paid, v_total));
    -- A bill with a CREDIT tender and money still owed is a credit bill, as on
    -- the web: process_sale books the part paid now as the customer's payment
    -- (method CASH; it has no parameter for another method).
    IF v_has_credit AND v_outstanding > 0 THEN
      v_method := 'CREDIT';
    END IF;
    IF v_outstanding > 0 AND v_customer IS NULL THEN
      RAISE EXCEPTION 'TILL_UNPAID_NEEDS_CUSTOMER: % of this bill is unpaid and no customer is named', v_outstanding
        USING ERRCODE = 'check_violation';
    END IF;
    IF p_bill ? 'client_total' THEN
      v_client_total := public._till_num(p_bill -> 'client_total');
      IF v_client_total IS NULL AND jsonb_typeof(p_bill -> 'client_total') <> 'null' THEN
        RAISE EXCEPTION 'TILL_BILL_INVALID: client_total must be a number' USING ERRCODE = 'invalid_parameter_value';
      END IF;
    END IF;
    IF p_bill ? 'cash_tendered' AND jsonb_typeof(p_bill -> 'cash_tendered') <> 'null' THEN
      v_tendered := public._till_num(p_bill -> 'cash_tendered');
      IF v_tendered IS NULL OR v_tendered < 0 THEN
        RAISE EXCEPTION 'TILL_BILL_INVALID: cash_tendered must be 0 or more' USING ERRCODE = 'invalid_parameter_value';
      END IF;
    END IF;

    -- ── flags, worked out against the server's figures before the sale ──
    -- Stock: per product (services excepted), at the location the sale will
    -- take from (process_sale's own choice when the till names none).
    v_loc_eff := COALESCE(v_location, (SELECT id FROM public.inventory_locations
                                        WHERE tenant_id = v_tenant AND type = 'WAREHOUSE'
                                        ORDER BY created_at ASC NULLS LAST LIMIT 1));
    SELECT jsonb_agg(jsonb_build_object('product_id', w.pid, 'name', p.name,
                                        'had', COALESCE(b.quantity, 0), 'sold', w.want,
                                        'short', w.want - GREATEST(COALESCE(b.quantity, 0), 0)) ORDER BY p.name)
      INTO v_short
      FROM (SELECT x.it ->> 'id' AS pid, sum((x.it ->> 'quantity')::numeric) AS want
              FROM jsonb_array_elements(v_items) x(it) GROUP BY 1) w
      JOIN public.products p ON p.id = w.pid AND p.tenant_id = v_tenant
      LEFT JOIN public.inventory_balances b
        ON b.product_id = w.pid AND b.tenant_id = v_tenant AND b.location_id = v_loc_eff
     WHERE COALESCE(p.product_type, 'GOODS') <> 'SERVICE'
       AND COALESCE(b.quantity, 0) < w.want;
    IF v_short IS NOT NULL AND (v_offline OR NOT v_block) THEN
      v_flags := v_flags || jsonb_build_object('kind', 'STOCK_BELOW_ZERO',
        'message', 'Sold more than the server''s stock' || CASE WHEN v_offline THEN ' while offline' ELSE '' END,
        'detail', jsonb_build_object('location_id', v_loc_eff, 'offline', v_offline, 'lines', v_short));
    END IF;
    -- (online, shop stops sale below zero: process_sale refuses, as today)

    IF v_customer IS NOT NULL AND v_outstanding > 0 THEN
      SELECT COALESCE(credit_limit, 0), COALESCE(outstanding_balance, 0) INTO v_limit, v_owes
        FROM public.clients WHERE id = v_customer AND tenant_id = v_tenant AND deleted_at IS NULL;
      IF COALESCE(v_limit, 0) > 0 AND COALESCE(v_owes, 0) + v_outstanding > v_limit AND v_offline THEN
        v_flags := v_flags || jsonb_build_object('kind', 'CREDIT_LIMIT_PASSED',
          'message', 'Credit limit passed on a bill made offline',
          'detail', jsonb_build_object('customer_id', v_customer, 'owed_before', ROUND(v_owes, 2),
                                       'this_bill_adds', v_outstanding, 'limit', ROUND(v_limit, 2)));
      END IF;
      -- (online: process_sale refuses with CREDIT_LIMIT_EXCEEDED, as today)
    END IF;

    IF v_client_total IS NOT NULL AND ROUND(v_client_total, 2) <> v_total THEN
      v_flags := v_flags || jsonb_build_object('kind', 'TOTAL_DIFFERS',
        'message', 'The till''s total is not the server''s; the server''s total was booked',
        'detail', jsonb_build_object('client_total', v_client_total, 'server_total', v_total,
                                     'difference', ROUND(v_client_total, 2) - v_total));
    END IF;
    IF v_nmethods > 1 OR v_paid > v_total
       OR (v_method = 'CREDIT' AND v_paid > 0 AND EXISTS (SELECT 1 FROM jsonb_object_keys(v_by_method) k WHERE k <> 'CASH')) THEN
      v_flags := v_flags || jsonb_build_object('kind', 'TENDER_BOOKED_DIFFERENTLY',
        'message', CASE WHEN v_method = 'CREDIT'
                        THEN 'Part paid on a credit bill; the part paid was booked as CASH (as on the web)'
                        WHEN v_nmethods > 1
                        THEN 'Paid by more than one method; the whole payment was booked as ' || v_method
                        ELSE 'Payments came to more than the bill; the bill was booked as paid in full' END,
        'detail', jsonb_build_object('payments', v_payments, 'booked_as', v_method,
                                     'paid', v_paid, 'total', v_total));
    END IF;
    IF NOT v_kept THEN
      v_flags := v_flags || jsonb_build_object('kind', 'SALE_TIME_NOT_KEPT',
        'message', 'The bill''s time is more than 60 days old or more than 10 minutes ahead; it is booked on its own date but timed when it arrived',
        'detail', jsonb_build_object('billed_at', v_billed_at, 'booked_date', v_date, 'server_time', now()));
    END IF;

    -- ── the sale itself: the same function web and phone call ──
    IF v_offline THEN
      PERFORM set_config('app.till_offline_accept', v_sale_id, true);
    END IF;
    PERFORM public.process_sale(
      p_id                 => v_sale_id,
      p_shop_id            => v_customer,
      p_items              => v_items,
      p_total_amount       => v_total,
      p_payment_method     => v_method,
      p_payment_status     => 'PAID',
      p_date               => v_date,
      p_user_id            => v_booked::uuid,
      p_location_id        => v_location,
      p_tenant_id          => v_tenant,
      p_delivery_method    => 'PICKUP',
      p_source_app         => 'TILL',
      p_paid_amount        => v_paid,
      p_discount           => (v_tot ->> 'discount')::numeric,
      p_sold_at            => v_billed_at,
      p_bill_no            => v_bill_no,
      p_gst_after_discount => (v_tot ->> 'gst_after_discount')::boolean);
    PERFORM set_config('app.till_offline_accept', '', true);

    -- The cash handed over, as the web's follow-up writes it.
    IF v_tendered IS NOT NULL THEN
      UPDATE public.sales SET amount_received = v_tendered WHERE id = v_sale_id AND tenant_id = v_tenant;
    END IF;

    SELECT array_agg(x ->> 'kind') INTO v_kinds FROM jsonb_array_elements(v_flags) x;
    INSERT INTO public.till_sales
      (sale_id, tenant_id, device_id, bill_no, offline, billed_at, cashier_id, booked_by, shift_id,
       payload, payload_hash, client_total, server_total, server_tax, discount, payments, booked_method, flags)
    VALUES
      (v_sale_id, v_tenant, v_device, v_bill_no, v_offline, v_billed_at, v_cashier, v_booked, v_shift,
       p_bill, v_hash, v_client_total, v_total, (v_tot ->> 'gst')::numeric, (v_tot ->> 'discount')::numeric,
       v_payments, v_method, COALESCE(v_kinds, '{}'))
    ON CONFLICT (sale_id) DO UPDATE   -- a row left behind by a shop restore
       SET tenant_id = EXCLUDED.tenant_id, device_id = EXCLUDED.device_id, bill_no = EXCLUDED.bill_no,
           offline = EXCLUDED.offline, billed_at = EXCLUDED.billed_at, cashier_id = EXCLUDED.cashier_id,
           booked_by = EXCLUDED.booked_by, shift_id = EXCLUDED.shift_id, payload = EXCLUDED.payload,
           payload_hash = EXCLUDED.payload_hash, client_total = EXCLUDED.client_total,
           server_total = EXCLUDED.server_total, server_tax = EXCLUDED.server_tax,
           discount = EXCLUDED.discount, payments = EXCLUDED.payments,
           booked_method = EXCLUDED.booked_method, flags = EXCLUDED.flags, updated_at = now();

    FOR f IN SELECT x FROM jsonb_array_elements(v_flags) x LOOP
      PERFORM public._till_flag(v_tenant, 'SALE', v_sale_id, v_sale_id, v_device, v_bill_no,
        f ->> 'kind', f ->> 'kind', f ->> 'message', f -> 'detail', NULL);
    END LOOP;
    -- A bill refused before and accepted now: its refusal is settled.
    UPDATE public.till_bill_exceptions
       SET status = 'RESOLVED', resolved_at = now(), resolved_by = v_uid,
           resolution_note = 'Accepted when sent again'
     WHERE tenant_id = v_tenant AND op = 'SALE' AND ref_id = v_sale_id AND kind = 'REFUSED' AND status = 'OPEN';

    SELECT s.bill_no, s."totalAmount" AS total, s."paidAmount" AS paid, s."paymentStatus" AS status,
           s."paymentMethod" AS method
      INTO v_sale FROM public.sales s WHERE s.id = v_sale_id AND s.tenant_id = v_tenant;
    v_out := jsonb_build_object(
      'ok', true, 'duplicate', false, 'sale_id', v_sale_id, 'bill_no', v_sale.bill_no,
      'total', v_sale.total, 'gst', (v_tot ->> 'gst')::numeric, 'discount', (v_tot ->> 'discount')::numeric,
      'paid', v_sale.paid, 'status', v_sale.status, 'payment_method', v_sale.method,
      'flags', COALESCE(to_jsonb(v_kinds), '[]'::jsonb), 'server_time', now());
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE, v_err = MESSAGE_TEXT;
    IF public._till_retryable(v_state) THEN
      RAISE;   -- a passing condition: the till sends the same bill again
    END IF;
    v_code := public._till_code(v_err, v_state, 'SERVER_REFUSED');
    v_exc := public._till_flag(v_tenant, 'SALE', v_sale_id, v_sale_id,
      CASE WHEN COALESCE(p_bill ->> 'device_id', '') ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
           THEN (p_bill ->> 'device_id')::uuid END,
      left(p_bill ->> 'bill_no', 32), 'REFUSED', v_code, v_err,
      jsonb_build_object('sqlstate', v_state), p_bill);
    RETURN jsonb_build_object('ok', false, 'refused', true, 'sale_id', v_sale_id, 'code', v_code,
                              'message', v_err, 'exception_id', v_exc, 'server_time', now());
  END;
  RETURN v_out;
END
$function$;
REVOKE ALL ON FUNCTION public.till_process_sale(jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.till_process_sale(jsonb) TO authenticated, service_role;

-- ── 7. void a till bill (decision 8: only once it is on the server) ─────────
CREATE FUNCTION public.till_void_sale(p_sale_id text, p_reason text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_uid    text := (auth.uid())::text;
  v_tenant uuid := public.current_tenant_id();
  v_sale   record;
  v_state  text;
  v_err    text;
  v_code   text;
  v_exc    uuid;
  v_found  boolean;
BEGIN
  IF v_uid IS NULL OR v_tenant IS NULL THEN
    RAISE EXCEPTION 'Access denied' USING ERRCODE = 'insufficient_privilege';
  END IF;
  IF COALESCE(p_sale_id, '') = '' THEN
    RAISE EXCEPTION 'TILL_BILL_INVALID: sale_id is required' USING ERRCODE = 'invalid_parameter_value';
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('till_sale:' || p_sale_id, 0));
  SELECT id, bill_no, voided_at INTO v_sale FROM public.sales WHERE id = p_sale_id AND tenant_id = v_tenant;
  v_found := FOUND;
  IF v_found AND v_sale.voided_at IS NOT NULL THEN
    RETURN jsonb_build_object('ok', true, 'duplicate', true, 'sale_id', p_sale_id, 'bill_no', v_sale.bill_no,
                              'voided_at', v_sale.voided_at, 'server_time', now());
  END IF;
  BEGIN
    IF NOT v_found THEN
      RAISE EXCEPTION 'TILL_SALE_UNKNOWN: the server has no bill % for this shop (send the bill first)', p_sale_id
        USING ERRCODE = 'no_data_found';
    END IF;
    PERFORM public.void_sale(p_sale_id, NULLIF(left(p_reason, 500), ''), v_uid::uuid);
    UPDATE public.till_bill_exceptions
       SET status = 'RESOLVED', resolved_at = now(), resolved_by = v_uid, resolution_note = 'Accepted when sent again'
     WHERE tenant_id = v_tenant AND op = 'VOID' AND ref_id = p_sale_id AND kind = 'REFUSED' AND status = 'OPEN';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE, v_err = MESSAGE_TEXT;
    IF public._till_retryable(v_state) THEN RAISE; END IF;
    v_code := public._till_code(v_err, v_state, 'SERVER_REFUSED');
    v_exc := public._till_flag(v_tenant, 'VOID', p_sale_id, p_sale_id, NULL, v_sale.bill_no, 'REFUSED', v_code, v_err,
      jsonb_build_object('sqlstate', v_state), jsonb_build_object('sale_id', p_sale_id, 'reason', p_reason));
    RETURN jsonb_build_object('ok', false, 'refused', true, 'sale_id', p_sale_id, 'code', v_code,
                              'message', v_err, 'exception_id', v_exc, 'server_time', now());
  END;
  RETURN jsonb_build_object('ok', true, 'duplicate', false, 'sale_id', p_sale_id, 'bill_no', v_sale.bill_no,
    'voided_at', (SELECT voided_at FROM public.sales WHERE id = p_sale_id), 'server_time', now());
END
$function$;
REVOKE ALL ON FUNCTION public.till_void_sale(text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.till_void_sale(text, text) TO authenticated, service_role;

-- ── 8. return against a till bill (decision 8) ──────────────────────────────
-- Lines come from the ORIGINAL bill (its rate, GST rate, name), never from
-- the till's prices; the till sends only product and quantity. A return is
-- refused if it takes back more than was sold less what was already taken
-- back. The refund is worked out by the server: process_sales_return does it
-- itself for a bill made by the GST-after-discount rule (EXCLUSIVE and
-- INCLUSIVE till bills); for a NONE bill it is the lines' value less their
-- share of the bill discount, ROUND(.,2).
CREATE FUNCTION public.till_process_return(p_return jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_uid     text := (auth.uid())::text;
  v_tenant  uuid := public.current_tenant_id();
  v_id      text;
  v_sale_id text;
  v_ret     record;
  v_sale    record;
  v_items   jsonb := '[]'::jsonb;
  e         jsonb;
  i         int;
  v_q       numeric;
  v_line    record;
  v_sold    numeric;
  v_back    numeric;
  v_value   numeric := 0;
  v_sub     numeric;
  v_total   numeric;
  v_date    date;
  v_client_total numeric;
  v_state   text;
  v_err     text;
  v_code    text;
  v_exc     uuid;
  v_out     jsonb;
  v_taken   boolean;
BEGIN
  IF v_uid IS NULL OR v_tenant IS NULL THEN
    RAISE EXCEPTION 'Access denied' USING ERRCODE = 'insufficient_privilege';
  END IF;
  IF jsonb_typeof(p_return) IS DISTINCT FROM 'object' THEN
    RAISE EXCEPTION 'TILL_BILL_INVALID: the return must be a JSON object' USING ERRCODE = 'invalid_parameter_value';
  END IF;
  v_id := p_return ->> 'return_id';
  IF v_id IS NULL OR v_id !~ '^[A-Za-z0-9][A-Za-z0-9_-]{7,63}$' THEN
    RAISE EXCEPTION 'TILL_BILL_INVALID: return_id must be 8 to 64 letters, digits, - or _' USING ERRCODE = 'invalid_parameter_value';
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('till_return:' || v_id, 0));
  SELECT id, tenant_id, sale_id, total_amount, deleted_at INTO v_ret FROM public.sales_returns WHERE id = v_id;
  v_taken := FOUND;
  IF v_taken AND v_ret.tenant_id = v_tenant THEN
    RETURN jsonb_build_object('ok', true, 'duplicate', true, 'return_id', v_id, 'sale_id', v_ret.sale_id,
                              'total_amount', v_ret.total_amount, 'reversed', v_ret.deleted_at IS NOT NULL,
                              'server_time', now());
  END IF;

  BEGIN
    IF v_taken THEN
      RAISE EXCEPTION 'TILL_SALE_ID_TAKEN: this return id is already used; make a new id' USING ERRCODE = 'unique_violation';
    END IF;
    v_sale_id := p_return ->> 'sale_id';
    SELECT s.id, s.bill_no, s."shopId" AS client_id, s.discount, s.voided_at, s.deleted_at,
           COALESCE(s.gst_after_discount, false) AS gad, c.name AS client_name
      INTO v_sale
      FROM public.sales s LEFT JOIN public.clients c ON c.id = s."shopId" AND c.tenant_id = s.tenant_id
     WHERE s.id = v_sale_id AND s.tenant_id = v_tenant;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'TILL_SALE_UNKNOWN: the server has no bill % for this shop (send the bill first)', COALESCE(v_sale_id, '(none)')
        USING ERRCODE = 'no_data_found';
    END IF;
    IF v_sale.voided_at IS NOT NULL OR v_sale.deleted_at IS NOT NULL THEN
      RAISE EXCEPTION 'TILL_RETURN_ON_VOID: bill % is voided or deleted; nothing can be returned against it', COALESCE(v_sale.bill_no, v_sale_id)
        USING ERRCODE = 'check_violation';
    END IF;
    IF jsonb_typeof(p_return -> 'lines') IS DISTINCT FROM 'array' OR jsonb_array_length(p_return -> 'lines') = 0 THEN
      RAISE EXCEPTION 'TILL_BILL_INVALID: a return needs at least one line' USING ERRCODE = 'invalid_parameter_value';
    END IF;
    FOR e, i IN SELECT x.it, x.ord FROM jsonb_array_elements(p_return -> 'lines') WITH ORDINALITY AS x(it, ord) LOOP
      v_q := public._till_num(e -> 'qty');
      IF v_q IS NULL OR v_q <= 0 THEN
        RAISE EXCEPTION 'TILL_BILL_INVALID: return line % has a bad quantity', i USING ERRCODE = 'invalid_parameter_value';
      END IF;
      SELECT si.product_id, si.product_name, si.rate, si.tax_rate, si.hsn_code INTO v_line
        FROM public.sale_items si
       WHERE si.sale_id = v_sale_id AND si.tenant_id = v_tenant AND si.deleted_at IS NULL
         AND si.product_id = e ->> 'product_id'
       ORDER BY si.line_no LIMIT 1;
      IF NOT FOUND THEN
        RAISE EXCEPTION 'TILL_RETURN_NOT_ON_BILL: product % is not on bill %', e ->> 'product_id', COALESCE(v_sale.bill_no, v_sale_id)
          USING ERRCODE = 'check_violation';
      END IF;
      SELECT COALESCE(sum(si.quantity), 0) INTO v_sold FROM public.sale_items si
       WHERE si.sale_id = v_sale_id AND si.tenant_id = v_tenant AND si.deleted_at IS NULL AND si.product_id = v_line.product_id;
      SELECT COALESCE(sum(ri.quantity), 0) INTO v_back
        FROM public.sales_return_items ri JOIN public.sales_returns r ON r.id = ri.return_id
       WHERE r.sale_id = v_sale_id AND r.tenant_id = v_tenant AND r.deleted_at IS NULL AND ri.deleted_at IS NULL
         AND ri.product_id = v_line.product_id;
      v_back := v_back + COALESCE((SELECT sum((x ->> 'quantity')::numeric) FROM jsonb_array_elements(v_items) x
                                    WHERE x ->> 'id' = v_line.product_id), 0);
      IF v_back + v_q > v_sold THEN
        RAISE EXCEPTION 'TILL_RETURN_TOO_MANY: % sold %, already returned %, this return asks for %',
          v_line.product_name, v_sold, v_back, v_q USING ERRCODE = 'check_violation';
      END IF;
      v_items := v_items || jsonb_build_object('id', v_line.product_id, 'name', v_line.product_name,
        'quantity', v_q, 'rate', v_line.rate, 'taxRate', v_line.tax_rate, 'cess', 0, 'hsn', v_line.hsn_code);
      v_value := v_value + v_q * v_line.rate;
    END LOOP;

    -- The server's refund (see the header); process_sales_return replaces it
    -- with its own line figure for a GST-after-discount bill.
    SELECT COALESCE(sum(line_total), 0) INTO v_sub FROM public.sale_items
     WHERE sale_id = v_sale_id AND tenant_id = v_tenant AND deleted_at IS NULL;
    v_total := ROUND(v_value - CASE WHEN v_sub > 0 THEN COALESCE(v_sale.discount, 0) * v_value / v_sub ELSE 0 END, 2);

    IF COALESCE(p_return ->> 'returned_at', '') ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}' THEN
      v_date := ((p_return ->> 'returned_at')::timestamptz AT TIME ZONE 'Asia/Kolkata')::date;
    ELSE
      v_date := (now() AT TIME ZONE 'Asia/Kolkata')::date;
    END IF;

    PERFORM public.process_sales_return(
      v_id, v_tenant, v_sale_id,
      (SELECT id FROM public.invoices WHERE id = 'INV-' || v_sale_id AND tenant_id = v_tenant),
      v_sale.client_id, v_sale.client_name, v_items, v_total,
      NULLIF(left(p_return ->> 'reason', 500), ''), v_date);

    SELECT total_amount INTO v_total FROM public.sales_returns WHERE id = v_id AND tenant_id = v_tenant;
    v_client_total := public._till_num(p_return -> 'client_total');
    IF v_client_total IS NOT NULL AND ROUND(v_client_total, 2) <> v_total THEN
      PERFORM public._till_flag(v_tenant, 'RETURN', v_id, v_sale_id, NULL, v_sale.bill_no, 'TOTAL_DIFFERS', 'TOTAL_DIFFERS',
        'The till''s refund is not the server''s; the server''s refund was booked',
        jsonb_build_object('client_total', v_client_total, 'server_total', v_total), NULL);
    END IF;
    UPDATE public.till_bill_exceptions
       SET status = 'RESOLVED', resolved_at = now(), resolved_by = v_uid, resolution_note = 'Accepted when sent again'
     WHERE tenant_id = v_tenant AND op = 'RETURN' AND ref_id = v_id AND kind = 'REFUSED' AND status = 'OPEN';
    v_out := jsonb_build_object('ok', true, 'duplicate', false, 'return_id', v_id, 'sale_id', v_sale_id,
                                'total_amount', v_total, 'server_time', now());
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE, v_err = MESSAGE_TEXT;
    IF public._till_retryable(v_state) THEN RAISE; END IF;
    v_code := public._till_code(v_err, v_state, 'SERVER_REFUSED');
    v_exc := public._till_flag(v_tenant, 'RETURN', v_id, v_sale_id, NULL, NULL, 'REFUSED', v_code, v_err,
      jsonb_build_object('sqlstate', v_state), p_return);
    RETURN jsonb_build_object('ok', false, 'refused', true, 'return_id', v_id, 'code', v_code,
                              'message', v_err, 'exception_id', v_exc, 'server_time', now());
  END;
  RETURN v_out;
END
$function$;
REVOKE ALL ON FUNCTION public.till_process_return(jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.till_process_return(jsonb) TO authenticated, service_role;

-- ── 9. the owner's list (decision 9; screens not built here) ────────────────
CREATE FUNCTION public.till_exceptions_list(p_status text DEFAULT 'OPEN'::text, p_limit integer DEFAULT 200)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_tenant uuid := public.current_tenant_id();
  v_status text := upper(COALESCE(NULLIF(trim(p_status), ''), 'OPEN'));
BEGIN
  IF v_tenant IS NULL OR NOT public.till_can_review() THEN
    RAISE EXCEPTION 'Access denied' USING ERRCODE = 'insufficient_privilege';
  END IF;
  IF v_status NOT IN ('OPEN', 'RESOLVED', 'ALL') THEN
    RAISE EXCEPTION 'TILL_BILL_INVALID: status must be OPEN, RESOLVED or ALL' USING ERRCODE = 'invalid_parameter_value';
  END IF;
  RETURN jsonb_build_object(
    'open_count', (SELECT count(*) FROM public.till_bill_exceptions WHERE tenant_id = v_tenant AND status = 'OPEN'),
    'refused_open', (SELECT count(*) FROM public.till_bill_exceptions
                      WHERE tenant_id = v_tenant AND status = 'OPEN' AND kind = 'REFUSED'),
    'items', COALESCE((
      SELECT jsonb_agg(to_jsonb(x) - 'tenant_id' ORDER BY x.last_at DESC)
        FROM (SELECT * FROM public.till_bill_exceptions
               WHERE tenant_id = v_tenant AND (v_status = 'ALL' OR status = v_status)
               ORDER BY last_at DESC
               LIMIT LEAST(GREATEST(COALESCE(p_limit, 200), 1), 1000)) x), '[]'::jsonb));
END
$function$;
REVOKE ALL ON FUNCTION public.till_exceptions_list(text, integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.till_exceptions_list(text, integer) TO authenticated, service_role;

CREATE FUNCTION public.till_exception_resolve(p_id uuid, p_note text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_tenant uuid := public.current_tenant_id();
  v_row    public.till_bill_exceptions;
BEGIN
  IF v_tenant IS NULL OR NOT public.till_can_review() THEN
    RAISE EXCEPTION 'Access denied' USING ERRCODE = 'insufficient_privilege';
  END IF;
  SELECT * INTO v_row FROM public.till_bill_exceptions WHERE id = p_id AND tenant_id = v_tenant FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'TILL_EXCEPTION_UNKNOWN: no such till exception in this shop' USING ERRCODE = 'no_data_found';
  END IF;
  IF v_row.status = 'RESOLVED' THEN
    RETURN jsonb_build_object('ok', true, 'duplicate', true, 'id', p_id, 'resolved_at', v_row.resolved_at);
  END IF;
  UPDATE public.till_bill_exceptions
     SET status = 'RESOLVED', resolved_at = now(), resolved_by = (auth.uid())::text,
         resolution_note = NULLIF(left(trim(COALESCE(p_note, '')), 500), '')
   WHERE id = p_id;
  RETURN jsonb_build_object('ok', true, 'duplicate', false, 'id', p_id, 'resolved_at', now());
END
$function$;
REVOKE ALL ON FUNCTION public.till_exception_resolve(uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.till_exception_resolve(uuid, text) TO authenticated, service_role;

DO $chk$
BEGIN
  IF EXISTS (SELECT 1 FROM public.shop_backup_tables() WHERE table_name IN ('till_sales', 'till_bill_exceptions')) THEN
    RAISE EXCEPTION 'till tables must not be part of a shop backup';
  END IF;
END $chk$;

NOTIFY pgrst, 'reload schema';
