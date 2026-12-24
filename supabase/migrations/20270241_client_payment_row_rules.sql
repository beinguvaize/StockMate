-- ==============================================================
-- 20270241 client_payment_row_rules (PRIVATE: not on main)
-- ==============================================================
-- Any login of a shop may record a client payment (settle_client_payment, or
-- the direct INSERT the phone uses). Who may collect is NOT changed here.
-- What is wrong whoever sends it is now refused, by one BEFORE trigger on
-- client_payments, so every path meets the same rules:
--   1. recorded_by is the signed-in login (auth.uid()); a sent value is
--      ignored, and an UPDATE cannot change it. A server job with no login
--      (service role, SQL) keeps what it writes.
--   2. client_id is a live client of the row's own shop.
--   3. amount is a real number above zero (NaN and Infinity were accepted).
--   4. date, when sent, is a real date, not after tomorrow (India) and not
--      more than 3 years back. 3 years: the phone's Collect calendar starts on
--      1 January two years ago, so all it offers in the past still passes. The
--      shop's creation date is no floor: a new shop enters receipts that are
--      older than its account. No date = today, as before.
-- Before all that, the row's shop must be the login's own (or the login a
-- global admin): the same rule and the same words as row security, which runs
-- only after this trigger. A login of another shop, or no login, learns
-- nothing about a client id.
-- An UPDATE is asked only about the columns it changes, so an old row that
-- breaks a rule can still be corrected, deleted or re-spread. An INSERT whose
-- id is already saved in that shop (an old phone's upsert, sent again) is
-- asked the same way, against the saved row: an identical resend passes even
-- if the client was deleted since. It can only end as that UPDATE, as DO
-- NOTHING or as a duplicate key.
--
-- Two rows the server makes from a bill:
--   * the counter payment process_sale writes with a new credit bill ('CP-' +
--     bill id): the bill's date is not judged (20270223: a wrong device clock
--     must not strand a paid bill), the client may have been deleted while the
--     bill waited offline, and recorded_by is the login the bill is booked by.
--   * settle_sale_payment's receipt on a bill ('CP-' + bill id + '-' + 10
--     characters): the bill's client may be deleted.
-- Both are known by the function that is writing (the call stack Postgres
-- keeps, PG_CONTEXT), not only by the row: a direct INSERT, or
-- settle_client_payment with such an id, is an ordinary payment even in the
-- same transaction as the bill. If either function is ever renamed, its name
-- must be changed here too; the test fails until it is.
-- A restore puts back exactly what was saved: the trigger stands aside.
-- It takes no lock (20270237's order is untouched) and changes no function.
-- Undo: supabase/tests/client_payment_row_rules_undo.sql

DO $mig$
BEGIN
  PERFORM set_config('lock_timeout', '10s', true);
  IF to_regprocedure('public.tg_client_payment_row_rules()') IS NOT NULL THEN
    RAISE EXCEPTION '20270241: already applied';
  END IF;
END $mig$;

CREATE FUNCTION public.tg_client_payment_row_rules() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path TO '' AS $function$
-- client_payment_row_rules (20270241)
DECLARE
  v_uid     text := (auth.uid())::text;
  v_today   date := (now() AT TIME ZONE 'Asia/Kolkata')::date;
  v_new     boolean := TG_OP = 'INSERT';   -- false too when the id is already saved
  v_old     public.client_payments;        -- the saved row, when there is one
  v_stack   text;
  v_counter boolean := false;   -- the counter payment of the bill being saved
  v_booked  text;
  v_deleted timestamptz;
  v_date    date;
BEGIN
  IF public.is_restoring() THEN RETURN NEW; END IF;

  -- 0. the login's own shop, before anything is looked up
  IF v_uid IS NOT NULL OR COALESCE(auth.role(), '') IN ('anon', 'authenticated') THEN
    IF NOT COALESCE(NEW.tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin() THEN
      RAISE EXCEPTION USING ERRCODE = '42501',
        MESSAGE = 'new row violates row-level security policy for table "client_payments"';
    END IF;
  END IF;

  IF TG_OP = 'UPDATE' THEN
    v_old := OLD;
  ELSE
    SELECT * INTO v_old FROM public.client_payments cp WHERE cp.id = NEW.id AND cp.tenant_id = NEW.tenant_id;
    v_new := NOT FOUND;
  END IF;

  IF v_new AND NEW.id LIKE 'CP-%' THEN
    GET DIAGNOSTICS v_stack = PG_CONTEXT;
    IF v_stack ~ '\nPL/pgSQL function (public\.)?process_sale\(' THEN
      SELECT s."bookedBy" INTO v_booked
        FROM public.sales s
       WHERE s.id = substr(NEW.id, 4) AND s.tenant_id = NEW.tenant_id AND s."shopId" = NEW.client_id;
      v_counter := FOUND;
    END IF;
  END IF;

  -- 1. who
  IF v_uid IS NOT NULL THEN
    IF NOT v_new THEN
      NEW.recorded_by := v_old.recorded_by;
    ELSIF v_counter AND EXISTS (SELECT 1 FROM public.users u
                                 WHERE u.id = v_booked AND (u.tenant_id = NEW.tenant_id OR u.id = v_uid)) THEN
      NEW.recorded_by := v_booked;
    ELSE
      NEW.recorded_by := v_uid;
    END IF;
  END IF;

  -- 2. whose
  IF v_new OR NEW.client_id IS DISTINCT FROM v_old.client_id OR NEW.tenant_id IS DISTINCT FROM v_old.tenant_id THEN
    SELECT c.deleted_at INTO v_deleted
      FROM public.clients c
     WHERE c.id = NEW.client_id AND c.tenant_id = NEW.tenant_id;
    IF NOT FOUND THEN
      RAISE EXCEPTION USING ERRCODE = '22023', HINT = 'PAYMENT_CLIENT_NOT_FOUND',
        MESSAGE = 'Payment not saved: this client was not found in your shop. Refresh the client list and pick the client again.';
    END IF;
    IF v_deleted IS NOT NULL AND NOT v_counter
       AND NOT (COALESCE(v_stack ~ '\nPL/pgSQL function (public\.)?settle_sale_payment\(', false)
                AND NEW.id LIKE 'CP-%-__________'
                AND EXISTS (SELECT 1 FROM public.sales s
                             WHERE s.id = substr(NEW.id, 4, length(NEW.id) - 14)
                               AND s.tenant_id = NEW.tenant_id AND s."shopId" = NEW.client_id
                               AND s.deleted_at IS NULL AND s.voided_at IS NULL)) THEN
      RAISE EXCEPTION USING ERRCODE = '22023', HINT = 'PAYMENT_CLIENT_DELETED',
        MESSAGE = 'Payment not saved: this client was deleted. Add the client again, then record the payment.';
    END IF;
  END IF;

  -- 3. how much
  IF (v_new OR NEW.amount IS DISTINCT FROM v_old.amount)
     AND (COALESCE(NEW.amount, 0) <= 0 OR NEW.amount IN ('NaN'::numeric, 'Infinity'::numeric)) THEN
    RAISE EXCEPTION USING ERRCODE = '22023', HINT = 'PAYMENT_AMOUNT_BAD',
      MESSAGE = 'Payment not saved: the amount must be more than zero.';
  END IF;

  -- 4. when
  IF (v_new OR NEW.date IS DISTINCT FROM v_old.date) AND NULLIF(btrim(NEW.date), '') IS NOT NULL AND NOT v_counter THEN
    -- a day, or a day and a time as the apps write it; nothing else after it (BC)
    IF NEW.date ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}([T ][0-9]{2}:[0-9]{2}(:[0-9]{2}([.][0-9]+)?)?(Z|[+-][0-9]{2}(:?[0-9]{2})?)?)?$' THEN
      BEGIN
        PERFORM NEW.date::timestamptz;
        v_date := left(NEW.date, 10)::date;
      EXCEPTION WHEN data_exception THEN
        v_date := NULL;   -- refused just below
      END;
    END IF;
    IF v_date IS NULL THEN
      RAISE EXCEPTION USING ERRCODE = '22023', HINT = 'PAYMENT_DATE_BAD',
        MESSAGE = 'Payment not saved: the date is not a real date. Pick the date again.';
    ELSIF v_date > v_today + 1 THEN
      RAISE EXCEPTION USING ERRCODE = '22023', HINT = 'PAYMENT_DATE_FUTURE',
        MESSAGE = format('Payment not saved: the date %s is in the future. Check the date on this device, then record the payment again.', to_char(v_date, 'DD Mon YYYY'));
    ELSIF v_date < (v_today - interval '3 years')::date THEN
      RAISE EXCEPTION USING ERRCODE = '22023', HINT = 'PAYMENT_DATE_OLD',
        MESSAGE = format('Payment not saved: the date %s is more than 3 years ago. Check the date, then record the payment again.', to_char(v_date, 'DD Mon YYYY'));
    END IF;
  END IF;

  RETURN NEW;
END $function$;

REVOKE ALL ON FUNCTION public.tg_client_payment_row_rules() FROM PUBLIC, anon, authenticated;

CREATE TRIGGER trg_client_payments_row_rules
  BEFORE INSERT OR UPDATE OF amount, date, client_id, tenant_id, recorded_by ON public.client_payments
  FOR EACH ROW EXECUTE FUNCTION public.tg_client_payment_row_rules();
