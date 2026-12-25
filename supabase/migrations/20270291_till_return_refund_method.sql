-- ============================================================================
-- A till return says how the money went back, and which shift it came out of
-- ============================================================================
--
-- till_process_return takes three optional fields in p_return:
--     refund_method  CASH | UPI | CARD | CREDIT
--     shift_id       the till's open shift (uuid)
--     device_id      the till (uuid); without it a shift is not counted
-- Neither sent: exactly as before (a walk-in is paid back in cash, a named
-- customer is credited, no shift knows of it).
--
--   * Walk-in: paid back in full, as before, from the account of the method
--     (CARD goes to the bank account, as a card sale does). CREDIT is refused:
--     there is nobody to credit.
--   * Named customer, CASH / UPI / CARD: the return is credited and the same
--     amount is paid out, with the client_refunds row the web writes for "Pay
--     back now" and by the same rule (_client_refund_insert, 20270188): at most
--     the credit the customer then holds. More is refused, and with it the
--     whole return, as on the web.
--   * Named customer, CREDIT: credited, no money moves.
--
-- WHO MAY PAY BACK. The web refuses a login without can_refund(). The till may
-- have handed the money over already, offline. _till_refund_without_right()
-- holds the choice: 'REFUSE' (now, the web's rule) or 'FLAG' (book it and put
-- it on the owner's list as REFUND_NOT_ALLOWED). To change it, replace that one
-- function.
--
-- _till_shift_expected takes the money a shift paid back off what the drawer
-- (and UPI, card) should hold. It reads the living client_refunds rows, so a
-- refund the owner deletes counts no more. CREDIT moves no money.
--
-- WHOSE SHIFT. A return counts in the shift it names only when that shift is of
-- this shop and of the till that sent it. If not, the return is booked all the same
-- (the money has gone out), counts in no shift, and is put on the owner's list as
-- SHIFT_NOT_COUNTED.
--
-- THE SAME RETURN AGAIN. Booked once, as before. When the second copy is not the
-- first one (another method, shift or quantity) it is put on the owner's list as
-- DUPLICATE_DIFFERS, as a bill is, and the answer says payload_differs.
--
-- TWO TILLS AT ONCE. The one that comes second is refused with TILL_RETURN_TOO_MANY
-- also when process_sales_return is the one that finds it.
--
-- till_returns: one row per till return, with what the till sent. Like till_sales it
-- stays out of backups (a file without it would be refused) and is written only by
-- the function.
--
-- With or without 20270253, which changes other lines of till_process_return. When both go in,
-- 20270253 goes first: it does not take the body this one leaves. The undos go the other way round.
-- No signature changes. process_sales_return is not touched.
-- Undo: supabase/tests/till_return_refund_method_undo.sql
-- ============================================================================

DO $chk$
BEGIN
  IF to_regclass('public.till_returns') IS NOT NULL THEN
    RAISE EXCEPTION '20270291: till_returns already exists: this migration has run';
  END IF;
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure('public.till_process_return(jsonb)')) NOT IN ('e0fe3d4e4e89b6171981b7536204f63d', 'dfd51c3113cccc3e3e058da373b9163e')  -- the second: after 20270253
     OR to_regprocedure('public.till_process_return(jsonb)') IS NULL
     OR (SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure('public._till_shift_expected(uuid,uuid,numeric)')) IS DISTINCT FROM 'f15e24e2574ad7070a41b5e5ad0f86a0' THEN
    RAISE EXCEPTION '20270291: till_process_return or _till_shift_expected is not the body this was written against; nothing changed';
  END IF;
  IF to_regprocedure('public._client_refund_insert(text,uuid,text,text,numeric,text,date,text,text,text)') IS NULL
     OR to_regprocedure('public.process_sales_return(text,uuid,text,text,text,text,jsonb,numeric,text,date,numeric,text)') IS NULL THEN
    RAISE EXCEPTION '20270291: apply 20270188 and 20270189 first';
  END IF;
END
$chk$;

CREATE TABLE public.till_returns (
  tenant_id      uuid        NOT NULL REFERENCES public.tenants(id) ON DELETE CASCADE,
  return_id      text        NOT NULL,
  shift_id       uuid,       -- the shift it counts in; NULL: in none
  device_id      uuid,
  refund_method  text        NOT NULL CHECK (refund_method IN ('CASH', 'UPI', 'CARD', 'CREDIT')),
  payload        jsonb       NOT NULL,
  payload_hash   text        NOT NULL,
  created_at     timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (tenant_id, return_id)
);
CREATE INDEX till_returns_tenant_shift ON public.till_returns (tenant_id, shift_id) WHERE shift_id IS NOT NULL;
ALTER TABLE public.till_returns ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.till_returns FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.till_returns TO authenticated;
GRANT ALL ON public.till_returns TO service_role;
CREATE POLICY till_returns_read ON public.till_returns FOR SELECT TO authenticated
  USING (tenant_id = (SELECT public.current_tenant_id()));

-- out of the backups, next to till_sales (the way 20270184 did it)
DO $p$
DECLARE
  v_src text;
  v_old text := E'\n  ]::text[]';
BEGIN
  SELECT prosrc INTO v_src FROM pg_proc
   WHERE proname = 'shop_backup_excluded' AND pronamespace = 'public'::regnamespace;
  IF v_src IS NULL OR (length(v_src) - length(replace(v_src, v_old, ''))) / length(v_old) <> 1 THEN
    RAISE EXCEPTION '20270291: anchor not found exactly once in shop_backup_excluded';
  END IF;
  EXECUTE format($f$CREATE OR REPLACE FUNCTION public.shop_backup_excluded()
RETURNS text[] LANGUAGE sql IMMUTABLE AS %L$f$, replace(v_src, v_old, ', ''till_returns''' || v_old));
END $p$;

-- two more kinds on the owner's list, added to those there are:
--   REFUND_NOT_ALLOWED  accepted; money paid back by a login that may not
--   SHIFT_NOT_COUNTED   accepted; the shift named is not this till's
DO $k$
DECLARE v_def text := (SELECT pg_get_constraintdef(oid) FROM pg_constraint WHERE conrelid = 'public.till_bill_exceptions'::regclass AND conname = 'till_bill_exceptions_kind_check');
BEGIN
  IF v_def IS NULL OR v_def !~ '\]\)\)\)$' THEN RAISE EXCEPTION '20270291: the list of kinds is not as expected; nothing changed'; END IF;
  ALTER TABLE public.till_bill_exceptions DROP CONSTRAINT till_bill_exceptions_kind_check;
  EXECUTE 'ALTER TABLE public.till_bill_exceptions ADD CONSTRAINT till_bill_exceptions_kind_check '
    || regexp_replace(v_def, '\]\)\)\)$', ', ''REFUND_NOT_ALLOWED''::text, ''SHIFT_NOT_COUNTED''::text])))');
END $k$;

CREATE FUNCTION public._till_refund_without_right()
 RETURNS text
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO 'public'
AS $function$
  -- 'REFUSE' = the web's rule; 'FLAG' = book it, on the owner's list (20270291)
  SELECT 'REFUSE'::text
$function$;
REVOKE ALL ON FUNCTION public._till_refund_without_right() FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public._till_shift_expected(p_tenant uuid, p_shift uuid, p_opening numeric)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO 'public'
AS $function$
  WITH moved AS (
    SELECT upper(p.x ->> 'method') AS m, (p.x ->> 'amount')::numeric AS a
      FROM public.till_sales ts
      JOIN public.sales s ON s.id = ts.sale_id AND s.tenant_id = ts.tenant_id
     CROSS JOIN LATERAL jsonb_array_elements(ts.payments) AS p(x)
     WHERE ts.tenant_id = p_tenant AND ts.shift_id = p_shift
       AND s.voided_at IS NULL AND s.deleted_at IS NULL
       AND upper(p.x ->> 'method') <> 'CREDIT'
    UNION ALL
    -- money paid back in this shift (20270291)
    SELECT tr.refund_method, -f.amount
      FROM public.till_returns tr
      JOIN public.client_refunds f ON f.tenant_id = tr.tenant_id AND f.id = 'RFD-' || tr.return_id
     WHERE tr.tenant_id = p_tenant AND tr.shift_id = p_shift AND f.deleted_at IS NULL
  ), pay AS (
    SELECT m, sum(a) AS a FROM moved GROUP BY m
  )
  SELECT jsonb_build_object('CASH', p_opening + COALESCE((SELECT a FROM pay WHERE m = 'CASH'), 0))
         || COALESCE((SELECT jsonb_object_agg(m, a) FROM pay WHERE m <> 'CASH'), '{}'::jsonb)
$function$;

DO $patch$
DECLARE
  v_def text := pg_get_functiondef('public.till_process_return(jsonb)'::regprocedure);
  i int;
  a text[][] := ARRAY[
    [E'  v_taken   boolean;\nBEGIN',
     $n$  v_taken   boolean;
  v_client  text;   -- 20270291: NULL = walk-in
  v_method  text;   -- 20270291: as the till sent it; NULL = not sent
  v_shift   uuid;   -- 20270291
  v_flag    boolean := false;  -- 20270291: paid back by a login that may not
  v_device  uuid;   -- 20270291
  v_no_shift text;  -- 20270291: why the shift named is not counted
  v_hash    text := md5(p_return::text);  -- 20270291: as till_process_sale does
  v_prev    public.till_returns;  -- 20270291
  v_differs boolean;  -- 20270291
  v_hint    text;   -- 20270291
BEGIN$n$],
    [E'  IF v_taken AND v_ret.tenant_id = v_tenant THEN\n    RETURN jsonb_build_object(''ok'', true, ''duplicate'', true, ''return_id'', v_id, ''sale_id'', v_ret.sale_id,\n',
     $n$  IF v_taken AND v_ret.tenant_id = v_tenant THEN
    -- 20270291: is it the same return? One from before has no row: it knew no method and no shift.
    SELECT * INTO v_prev FROM public.till_returns WHERE tenant_id = v_tenant AND return_id = v_id;
    v_differs := CASE WHEN FOUND THEN v_prev.payload_hash <> v_hash ELSE p_return ?| ARRAY['refund_method', 'shift_id'] END;
    IF v_differs THEN
      PERFORM public._till_flag(v_tenant, 'RETURN', v_id, v_ret.sale_id, v_prev.device_id,
        (SELECT bill_no FROM public.sales WHERE id = v_ret.sale_id AND tenant_id = v_tenant), 'DUPLICATE_DIFFERS', 'DUPLICATE_DIFFERS',
        'A return with this id was already saved; this copy differs and was not applied',
        jsonb_build_object('saved_hash', v_prev.payload_hash, 'sent_hash', v_hash), p_return);
    END IF;
    RETURN jsonb_build_object('ok', true, 'duplicate', true, 'payload_differs', v_differs, 'return_id', v_id, 'sale_id', v_ret.sale_id,
$n$],
    [E'    IF jsonb_typeof(p_return -> ''lines'') IS DISTINCT FROM ''array''',
     $n$    -- 20270291: how the money goes back, and out of which shift
    v_client := NULLIF(btrim(COALESCE(v_sale.client_id, '')), '');
    v_method := NULLIF(upper(btrim(COALESCE(p_return ->> 'refund_method', ''))), '');
    IF v_method NOT IN ('CASH', 'UPI', 'CARD', 'CREDIT') THEN
      RAISE EXCEPTION 'TILL_BILL_INVALID: refund_method must be CASH, UPI, CARD or CREDIT' USING ERRCODE = 'invalid_parameter_value';
    END IF;
    IF v_method = 'CREDIT' AND v_client IS NULL THEN
      RAISE EXCEPTION 'TILL_BILL_INVALID: a return with no customer cannot be kept as credit' USING ERRCODE = 'invalid_parameter_value';
    END IF;
    IF COALESCE(p_return ->> 'shift_id', '') <> '' THEN
      IF (p_return ->> 'shift_id') !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
        RAISE EXCEPTION 'TILL_BILL_INVALID: shift_id must be a uuid' USING ERRCODE = 'invalid_parameter_value';
      END IF;
      v_shift := (p_return ->> 'shift_id')::uuid;
    END IF;
    IF COALESCE(p_return ->> 'device_id', '') <> '' THEN
      IF (p_return ->> 'device_id') !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
        RAISE EXCEPTION 'TILL_BILL_INVALID: device_id must be the till''s device id' USING ERRCODE = 'invalid_parameter_value';
      END IF;
      v_device := (p_return ->> 'device_id')::uuid;
    END IF;
    IF v_shift IS NOT NULL THEN
      SELECT CASE WHEN v_device IS NULL THEN 'NO_DEVICE' WHEN ss.device_id <> v_device THEN 'OTHER_TILL' END INTO v_no_shift
        FROM public.till_shift_sessions ss WHERE ss.id = v_shift AND ss.tenant_id = v_tenant;
      IF NOT FOUND THEN v_no_shift := 'UNKNOWN'; END IF;
      IF v_no_shift IS NOT NULL THEN v_shift := NULL; END IF;
    END IF;
    IF v_client IS NOT NULL AND v_method <> 'CREDIT' AND NOT public.can_refund() THEN
      IF public._till_refund_without_right() <> 'FLAG' THEN
        RAISE EXCEPTION 'REFUND_NOT_ALLOWED: Only the owner, or a login allowed to edit Sales, can pay money back.' USING ERRCODE = '42501';
      END IF;
      v_flag := true;
    END IF;
    IF jsonb_typeof(p_return -> 'lines') IS DISTINCT FROM 'array'$n$],
    [E'      NULLIF(left(p_return ->> ''reason'', 500), ''''), v_date);\n\n'
     || E'    SELECT total_amount INTO v_total FROM public.sales_returns WHERE id = v_id AND tenant_id = v_tenant;\n',
     $n$      NULLIF(left(p_return ->> 'reason', 500), ''), v_date,
      -- 20270291: a walk-in is paid back in full by process_sales_return itself
      NULL, CASE WHEN v_client IS NULL THEN CASE v_method WHEN 'CARD' THEN 'BANK' ELSE v_method END END);

    SELECT total_amount INTO v_total FROM public.sales_returns WHERE id = v_id AND tenant_id = v_tenant;

    -- 20270291: a named customer is paid the server's figure, known only now
    IF v_client IS NOT NULL AND v_method <> 'CREDIT' AND v_total > 0 THEN
      BEGIN
        PERFORM public._client_refund_insert('RFD-' || v_id, v_tenant, v_client, v_id, v_total,
          CASE v_method WHEN 'CARD' THEN 'BANK' ELSE v_method END, v_date, NULL, NULL, 'RETURN');
      EXCEPTION WHEN raise_exception THEN
        GET STACKED DIAGNOSTICS v_code = PG_EXCEPTION_HINT, v_err = MESSAGE_TEXT;
        RAISE EXCEPTION '%: %', COALESCE(NULLIF(v_code, ''), 'SERVER_REFUSED'), v_err;
      END;
      IF v_flag THEN
        PERFORM public._till_flag(v_tenant, 'RETURN', v_id, v_sale_id, NULL, v_sale.bill_no, 'REFUND_NOT_ALLOWED', 'REFUND_NOT_ALLOWED',
          'Money was paid back by a login that may not pay money back; it was booked',
          jsonb_build_object('refund_method', v_method, 'amount', v_total, 'login', v_uid), NULL);
      END IF;
    END IF;
    v_method := COALESCE(v_method, CASE WHEN v_client IS NULL THEN 'CASH' ELSE 'CREDIT' END);
    INSERT INTO public.till_returns (tenant_id, return_id, shift_id, device_id, refund_method, payload, payload_hash)
    VALUES (v_tenant, v_id, v_shift, v_device, v_method, p_return, v_hash)
    ON CONFLICT (tenant_id, return_id) DO UPDATE   -- a row left behind by a shop restore
       SET shift_id = EXCLUDED.shift_id, device_id = EXCLUDED.device_id, refund_method = EXCLUDED.refund_method,
           payload = EXCLUDED.payload, payload_hash = EXCLUDED.payload_hash;
    IF v_no_shift IS NOT NULL THEN
      PERFORM public._till_flag(v_tenant, 'RETURN', v_id, v_sale_id, v_device, v_sale.bill_no, 'SHIFT_NOT_COUNTED', 'SHIFT_NOT_COUNTED',
        CASE v_no_shift WHEN 'OTHER_TILL' THEN 'The return names another till''s shift; it was booked and counts in no shift'
                        WHEN 'NO_DEVICE' THEN 'The return names a shift but not its till; it was booked and counts in no shift'
                        ELSE 'The return names a shift this shop does not have; it was booked and counts in no shift' END,
        jsonb_build_object('reason', v_no_shift, 'shift_id', p_return ->> 'shift_id', 'refund_method', v_method, 'amount', v_total), NULL);
    END IF;
$n$],
    [E'    GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE, v_err = MESSAGE_TEXT;\n',
     $n$    GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE, v_err = MESSAGE_TEXT, v_hint = PG_EXCEPTION_HINT;
$n$],
    [E'    v_code := public._till_code(v_err, v_state, ''SERVER_REFUSED'');\n',
     $n$    -- 20270291: another return of the bill came in between
    v_code := CASE WHEN v_hint = 'RETURN_QTY_EXCEEDS_SOLD' THEN 'TILL_RETURN_TOO_MANY' ELSE public._till_code(v_err, v_state, 'SERVER_REFUSED') END;
$n$]];
BEGIN
  FOR i IN 1 .. array_length(a, 1) LOOP
    IF (length(v_def) - length(replace(v_def, a[i][1], ''))) / length(a[i][1]) <> 1 THEN
      RAISE EXCEPTION '20270291: till_process_return anchor % not found exactly once', i;
    END IF;
    v_def := replace(v_def, a[i][1], a[i][2]);
  END LOOP;
  EXECUTE v_def;
END $patch$;

DO $post$
BEGIN
  IF has_function_privilege('anon', 'public.till_process_return(jsonb)', 'EXECUTE')
     OR NOT has_function_privilege('authenticated', 'public.till_process_return(jsonb)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public._till_shift_expected(uuid,uuid,numeric)', 'EXECUTE')
     OR has_table_privilege('authenticated', 'public.till_returns', 'INSERT, UPDATE, DELETE')
     OR NOT 'till_returns' = ANY (public.shop_backup_excluded()) THEN
    RAISE EXCEPTION '20270291: self-check failed';
  END IF;
END $post$;

NOTIFY pgrst, 'reload schema';
