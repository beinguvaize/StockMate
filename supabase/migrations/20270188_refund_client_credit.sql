-- ============================================================================
-- Cash return and refund, part 3 of 4: the refund rule and its actions
-- ============================================================================
--
-- ONE rule for every path (web, phone, till; "pay back now" on a return and
-- "pay back credit" later): _client_refund_insert. Internal (service_role
-- only); called by refund_client_credit here and by process_sales_return
-- (20270189).
--
--   1. Method is CASH, UPI or BANK (HINT REFUND_METHOD). Amount above zero
--      (HINT REFUND_AMOUNT). A named account must be this shop's (HINT
--      REFUND_ACCOUNT).
--   2. With a return: the return must exist and be live (RETURN_NOT_FOUND),
--      its bill not voided (BILL_IS_VOIDED), the refund's customer must be
--      the return's (REFUND_CLIENT_MISMATCH), and the amount at most the
--      return's value less what was already paid back on it
--      (REFUND_OVER_RETURN).
--   3. Named customer: the customer row is LOCKED (SELECT ... FOR UPDATE), so
--      two refunds at once queue up and the second sees the first; then the
--      amount must be at most the credit the customer holds right now,
--      GREATEST(0, -_client_balance) (REFUND_OVER_CREDIT). A customer who
--      still owes us has 0 credit: the return only lowers what they owe.
--   4. Walk-in (no customer): a return is required (WALKIN_NEEDS_RETURN) and
--      the amount must be the return's full value (WALKIN_REFUND_IS_FULL).
--   5. Insert. The triggers of 20270187 post the cash book, the GL and the
--      balance. Every refusal RAISEs with a plain message the apps show and a
--      HINT code they can branch on; nothing is swallowed.
--
-- Who may pay money back (decision 1): can_refund() = the shop owner, a
-- platform admin, or a Custom login with Sales "edit". It is the existing
-- server-side "may edit Sales" test, till_can_review() (20270184); there is no
-- other server-side Sales-edit check. NOTE: the web's own permission model
-- (AuthContext.hasPermission) also lets the STAFF, SALES and DRIVER role
-- templates edit Sales; till_can_review does not, so those logins are refused
-- here. Deleting a refund: owner (or platform admin) only, is_tenant_admin().
--
-- refund_client_credit  "Pay back credit". Retry-safe: claims
--   processed_ops ('refund_client_credit', '<tenant>:<id>'), and the refund id
--   is the table's primary key; a repeat answers {duplicate:true, ...} with
--   the first refund and pays nothing.
-- delete_client_refund  soft delete; the triggers take the cash-book row and
--   the journal away and give the credit back. A refund is never edited.
-- client_refund_limit   read-only: the most that may be paid back now, or on a
--   return of a given value not yet recorded (for the "Pay back now" line).
-- ============================================================================

CREATE FUNCTION public.can_refund()
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  -- client_refunds (20270188): owner, platform admin, or a Custom login with
  -- permissions.sales.edit -- the server's existing "may edit Sales" test.
  SELECT public.till_can_review()
$function$;

REVOKE ALL ON FUNCTION public.can_refund() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.can_refund() TO authenticated, service_role;

CREATE FUNCTION public._refund_money(p numeric)
 RETURNS text
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO 'public'
AS $function$
  SELECT 'Rs ' || to_char(COALESCE(p, 0), 'FM999999999990.00')
$function$;
REVOKE ALL ON FUNCTION public._refund_money(numeric) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._refund_money(numeric) TO service_role;

CREATE FUNCTION public._client_refund_insert(
  p_id         text,
  p_tenant_id  uuid,
  p_client_id  text,
  p_return_id  text,
  p_amount     numeric,
  p_method     text,
  p_date       date,
  p_account_id text,
  p_notes      text,
  p_source     text)
 RETURNS numeric
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- client_refunds (20270188): the one refund rule. Returns the credit the
-- customer holds after the refund (0 for a walk-in).
DECLARE
  v_client  text := NULLIF(btrim(COALESCE(p_client_id, '')), '');
  v_method  text := UPPER(btrim(COALESCE(p_method, '')));
  v_amount  numeric := ROUND(p_amount, 2);
  v_ret     record;
  v_value   numeric;
  v_done    numeric;
  v_credit  numeric;
BEGIN
  IF p_id IS NULL OR btrim(p_id) = '' THEN
    RAISE EXCEPTION USING MESSAGE = 'The refund has no id. Close the screen and try again.', HINT = 'REFUND_NO_ID';
  END IF;
  IF v_method NOT IN ('CASH', 'UPI', 'BANK') THEN
    RAISE EXCEPTION USING
      MESSAGE = 'Choose how the money is paid back: Cash, UPI or Bank.',
      HINT    = 'REFUND_METHOD', ERRCODE = '22023';
  END IF;
  IF v_amount IS NULL OR v_amount <= 0 THEN
    RAISE EXCEPTION USING MESSAGE = 'Enter an amount above zero to pay back.', HINT = 'REFUND_AMOUNT', ERRCODE = '22023';
  END IF;
  IF p_account_id IS NOT NULL AND NOT EXISTS (
       SELECT 1 FROM public.accounts
        WHERE id = p_account_id AND tenant_id = p_tenant_id AND deleted_at IS NULL AND type <> 'LOAN') THEN
    RAISE EXCEPTION USING MESSAGE = 'That cash or bank account is not in this shop.', HINT = 'REFUND_ACCOUNT';
  END IF;

  -- The customer first, locked: two refunds of the same credit queue here.
  IF v_client IS NOT NULL THEN
    PERFORM 1 FROM public.clients
      WHERE id = v_client AND tenant_id = p_tenant_id AND deleted_at IS NULL
      FOR UPDATE;
    IF NOT FOUND THEN
      RAISE EXCEPTION USING MESSAGE = 'Customer not found in this shop.', HINT = 'REFUND_CLIENT_NOT_FOUND';
    END IF;
  END IF;

  IF p_return_id IS NOT NULL THEN
    SELECT r.*, s.voided_at AS sale_voided_at INTO v_ret
      FROM public.sales_returns r
      LEFT JOIN public.sales s ON s.id = r.sale_id AND s.tenant_id = r.tenant_id
     WHERE r.id = p_return_id AND r.tenant_id = p_tenant_id AND r.deleted_at IS NULL;
    IF NOT FOUND THEN
      RAISE EXCEPTION USING MESSAGE = 'That return was not found, or it was undone.', HINT = 'RETURN_NOT_FOUND';
    END IF;
    IF v_ret.sale_voided_at IS NOT NULL THEN
      RAISE EXCEPTION USING
        MESSAGE = 'This bill is voided. Unvoid it first, then record or undo its return.',
        HINT    = 'BILL_IS_VOIDED';
    END IF;
    IF NULLIF(btrim(COALESCE(v_ret.client_id, '')), '') IS DISTINCT FROM v_client THEN
      RAISE EXCEPTION USING MESSAGE = 'This refund is not for the customer on that return.', HINT = 'REFUND_CLIENT_MISMATCH';
    END IF;
    v_value := ROUND(COALESCE(v_ret.total_amount, 0), 2);
    SELECT COALESCE(SUM(amount), 0) INTO v_done
      FROM public.client_refunds
     WHERE tenant_id = p_tenant_id AND return_id = p_return_id AND deleted_at IS NULL;
    IF v_client IS NULL THEN
      IF v_amount <> v_value THEN
        RAISE EXCEPTION USING
          MESSAGE = format('A walk-in return is paid back in full: %s.', public._refund_money(v_value)),
          HINT    = 'WALKIN_REFUND_IS_FULL';
      END IF;
    END IF;
    IF v_amount > v_value - v_done THEN
      RAISE EXCEPTION USING
        MESSAGE = format('Only %s of this return can still be paid back.', public._refund_money(GREATEST(0, v_value - v_done))),
        HINT    = 'REFUND_OVER_RETURN';
    END IF;
  ELSIF v_client IS NULL THEN
    RAISE EXCEPTION USING
      MESSAGE = 'Choose the customer to pay back. A walk-in refund is made with its return.',
      HINT    = 'WALKIN_NEEDS_RETURN';
  END IF;

  IF v_client IS NOT NULL THEN
    v_credit := GREATEST(0, -COALESCE(public._client_balance(p_tenant_id, v_client), 0));
    IF v_amount > v_credit THEN
      RAISE EXCEPTION USING
        MESSAGE = CASE WHEN v_credit = 0
                       THEN 'This customer holds no credit to pay back. A return on an unpaid bill only lowers what they owe.'
                       ELSE format('Only %s can be paid back: that is the credit this customer holds.', public._refund_money(v_credit)) END,
        HINT    = 'REFUND_OVER_CREDIT';
    END IF;
  END IF;

  INSERT INTO public.client_refunds
    (id, tenant_id, client_id, return_id, amount, method, account_id, date, notes, recorded_by, source)
  VALUES
    (p_id, p_tenant_id, v_client, p_return_id, v_amount, v_method, p_account_id,
     COALESCE(p_date, (now() AT TIME ZONE 'Asia/Kolkata')::date),
     NULLIF(left(btrim(COALESCE(p_notes, '')), 500), ''), auth.uid()::text, p_source);

  IF v_client IS NULL THEN RETURN 0; END IF;
  RETURN GREATEST(0, -COALESCE(public._client_balance(p_tenant_id, v_client), 0));
END;
$function$;

REVOKE ALL ON FUNCTION public._client_refund_insert(text, uuid, text, text, numeric, text, date, text, text, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._client_refund_insert(text, uuid, text, text, numeric, text, date, text, text, text) TO service_role;

CREATE FUNCTION public.refund_client_credit(
  p_id         text,
  p_tenant_id  uuid,
  p_client_id  text,
  p_amount     numeric,
  p_method     text,
  p_date       date,
  p_account_id text DEFAULT NULL,
  p_notes      text DEFAULT NULL)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- client_refunds (20270188): "Pay back credit".
DECLARE
  v_row    record;
  v_credit numeric;
BEGIN
  IF NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Access denied';
  END IF;
  IF NOT public.can_refund() THEN
    RAISE EXCEPTION USING
      MESSAGE = 'Only the owner, or a login allowed to edit Sales, can pay money back.',
      HINT    = 'REFUND_NOT_ALLOWED', ERRCODE = '42501';
  END IF;
  IF p_id IS NULL OR btrim(p_id) = '' THEN
    RAISE EXCEPTION USING MESSAGE = 'The refund has no id. Close the screen and try again.', HINT = 'REFUND_NO_ID';
  END IF;

  -- A resend of the same id (double tap, a retry after a dropped signal)
  -- pays nothing and answers with the first refund.
  INSERT INTO public.processed_ops (fn, op_id, tenant_id)
  VALUES ('refund_client_credit', p_tenant_id::text || ':' || p_id, p_tenant_id)
  ON CONFLICT DO NOTHING;
  IF NOT FOUND OR EXISTS (SELECT 1 FROM public.client_refunds WHERE id = p_id AND tenant_id = p_tenant_id) THEN
    SELECT * INTO v_row FROM public.client_refunds WHERE id = p_id AND tenant_id = p_tenant_id;
    IF NOT FOUND THEN
      -- claimed by a call that is still running or was rolled back elsewhere
      RETURN jsonb_build_object('duplicate', true, 'refund_id', p_id);
    END IF;
    RETURN jsonb_build_object(
      'duplicate',   true,
      'refund_id',   v_row.id,
      'client_id',   v_row.client_id,
      'amount',      v_row.amount,
      'method',      v_row.method,
      'deleted',     v_row.deleted_at IS NOT NULL,
      'credit_left', CASE WHEN v_row.client_id IS NULL THEN 0
                          ELSE GREATEST(0, -COALESCE(public._client_balance(p_tenant_id, v_row.client_id), 0)) END);
  END IF;

  IF NULLIF(btrim(COALESCE(p_client_id, '')), '') IS NULL THEN
    RAISE EXCEPTION USING
      MESSAGE = 'Choose the customer to pay back. A walk-in refund is made with its return.',
      HINT    = 'WALKIN_NEEDS_RETURN';
  END IF;

  v_credit := public._client_refund_insert(p_id, p_tenant_id, p_client_id, NULL, p_amount, p_method,
                                           p_date, p_account_id, p_notes, 'CREDIT');
  RETURN jsonb_build_object(
    'duplicate',   false,
    'refund_id',   p_id,
    'client_id',   btrim(p_client_id),
    'amount',      ROUND(p_amount, 2),
    'method',      UPPER(btrim(p_method)),
    'deleted',     false,
    'credit_left', v_credit);
END;
$function$;

REVOKE ALL ON FUNCTION public.refund_client_credit(text, uuid, text, numeric, text, date, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.refund_client_credit(text, uuid, text, numeric, text, date, text, text) TO authenticated, service_role;

CREATE FUNCTION public.delete_client_refund(p_tenant_id uuid, p_refund_id text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- client_refunds (20270188): owner only; soft delete, the triggers reverse
-- the cash book, the GL journal and the balance.
DECLARE
  v_row record;
BEGIN
  IF NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Access denied';
  END IF;
  IF NOT public.is_tenant_admin() THEN
    RAISE EXCEPTION USING
      MESSAGE = 'Only the shop owner can delete a refund.',
      HINT    = 'REFUND_DELETE_OWNER_ONLY', ERRCODE = '42501';
  END IF;

  SELECT * INTO v_row FROM public.client_refunds WHERE id = p_refund_id AND tenant_id = p_tenant_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING MESSAGE = 'Refund not found in this shop.', HINT = 'REFUND_NOT_FOUND';
  END IF;
  IF v_row.deleted_at IS NOT NULL THEN
    RETURN jsonb_build_object('deleted', true, 'already', true, 'refund_id', p_refund_id);
  END IF;

  IF v_row.client_id IS NOT NULL THEN
    PERFORM 1 FROM public.clients WHERE id = v_row.client_id AND tenant_id = p_tenant_id FOR UPDATE;
  END IF;
  UPDATE public.client_refunds SET deleted_at = now()
   WHERE id = p_refund_id AND tenant_id = p_tenant_id AND deleted_at IS NULL;

  RETURN jsonb_build_object(
    'deleted', true, 'already', false, 'refund_id', p_refund_id,
    'credit_left', CASE WHEN v_row.client_id IS NULL THEN 0
                        ELSE GREATEST(0, -COALESCE(public._client_balance(p_tenant_id, v_row.client_id), 0)) END);
END;
$function$;

REVOKE ALL ON FUNCTION public.delete_client_refund(uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.delete_client_refund(uuid, text) TO authenticated, service_role;

CREATE FUNCTION public.client_refund_limit(p_tenant_id uuid, p_client_id text, p_return_value numeric DEFAULT NULL)
 RETURNS numeric
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- client_refunds (20270188), read-only. The most that may be paid back:
--   no p_return_value : the credit the customer holds now.
--   p_return_value    : on a return of that value about to be recorded --
--                       the credit they would hold after it, at most the value.
--   walk-in (no customer): the return value (paid back in full).
DECLARE
  v_client text := NULLIF(btrim(COALESCE(p_client_id, '')), '');
  v_bal    numeric;
BEGIN
  IF NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Access denied';
  END IF;
  IF v_client IS NULL THEN
    RETURN GREATEST(0, ROUND(COALESCE(p_return_value, 0), 2));
  END IF;
  v_bal := COALESCE(public._client_balance(p_tenant_id, v_client), 0);
  IF p_return_value IS NULL THEN
    RETURN GREATEST(0, -v_bal);
  END IF;
  RETURN LEAST(GREATEST(0, ROUND(p_return_value, 2)), GREATEST(0, -(v_bal - ROUND(p_return_value, 2))));
END;
$function$;

REVOKE ALL ON FUNCTION public.client_refund_limit(uuid, text, numeric) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.client_refund_limit(uuid, text, numeric) TO authenticated, service_role;

DO $chk$
DECLARE f text;
BEGIN
  FOREACH f IN ARRAY ARRAY['refund_client_credit', 'delete_client_refund', 'client_refund_limit',
                           'can_refund', '_client_refund_insert', '_refund_money'] LOOP
    IF (SELECT count(*) FROM pg_proc WHERE proname = f AND pronamespace = 'public'::regnamespace) <> 1 THEN
      RAISE EXCEPTION '%: not exactly one signature', f;
    END IF;
    IF has_function_privilege('anon', (SELECT oid FROM pg_proc WHERE proname = f AND pronamespace = 'public'::regnamespace), 'EXECUTE') THEN
      RAISE EXCEPTION '%: anon may execute it', f;
    END IF;
  END LOOP;
  IF has_function_privilege('authenticated', 'public._client_refund_insert(text,uuid,text,text,numeric,text,date,text,text,text)', 'EXECUTE') THEN
    RAISE EXCEPTION '_client_refund_insert is callable by clients';
  END IF;
END $chk$;

NOTIFY pgrst, 'reload schema';
