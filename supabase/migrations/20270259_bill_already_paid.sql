-- ============================================================================
-- settle_sale_payment refuses a bill that owes nothing (BILL_ALREADY_PAID)
-- ============================================================================
--
-- GOES IN AFTER 20270237 AND 20270240 (checked): it stands on their body.
--
-- A payment on a bill already paid (on another till, or on a screen behind the server) was cut to 0 and
-- answered as success. Cash could be taken twice with no record of it.
--
-- After:
--   * a bill that owes nothing: refused, SQLSTATE 22023,
--       "Bill N is already paid in full, so this payment was not recorded."    hint BILL_ALREADY_PAID
--     decided on the row already locked FOR UPDATE. Nothing is written, the op id is not used up;
--   * after the resend answer: a retry of a payment that landed is still answered duplicate: true, though
--     that payment paid the bill;
--   * after the check of 20270240: a voided or deleted bill is still said to be voided or deleted;
--   * a bill that owes less than was sent: still capped, not refused, the same answer.
--
-- One part is added, nothing else changes, checked by the md5 of the code without comments and without the
-- line of 20270210. Same signature, owner, grants and settings (checked). Run twice, the second run changes
-- nothing. The restore guard is in the triggers and is not touched. No row is written or repaired.
--
-- Undo: supabase/tests/bill_already_paid_undo.sql (exact; before the undo of 20270240 and 20270237)
-- Test: supabase/tests/bill_already_paid_local.sh (local Postgres 17)
-- ============================================================================

SET LOCAL lock_timeout = '10s';

DO $patch$
DECLARE
  v_was  text := $was$  -- The replay the receipt's trigger runs is the only writer of the bill's
$was$;
  v_new  text := $new$  -- bill_already_paid (20270259): what this bill still owes, on the row locked above. Nothing: refused,
  -- so the money in the cashier's hand is never answered as taken. After the resend answer: a retry of
  -- a payment that landed is still a duplicate. The refusal gives the op id back.
  DECLARE v_due numeric := v_total - ROUND(COALESCE(v_sale."paidAmount", 0)::numeric, 2);
  BEGIN
    -- A settled non-credit bill (PAID, COMPLETED, a legacy cash sale) that no receipt touches: the
    -- replay never puts receipt money on it, so there is nothing to take.
    IF v_due <= 0
       OR (v_pinned
           AND UPPER(COALESCE(v_sale."paymentStatus", '')) NOT IN ('UNPAID','PARTIAL','PENDING','CREDIT')
           AND COALESCE(v_sale.receipt_paid, 0) = 0) THEN
      RAISE EXCEPTION USING ERRCODE = '22023', HINT = 'BILL_ALREADY_PAID',
        MESSAGE = format('Bill %s is already paid in full, so this payment was not recorded.', p_sale_id);
    END IF;
  END;

  -- The replay the receipt's trigger runs is the only writer of the bill's
$new$;
  v_oid  oid;
  v_n    int;
  v_src  text;
  v_code text;
  v_meta text;
BEGIN
  SELECT count(*), min(oid::bigint)::oid INTO v_n, v_oid FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = 'settle_sale_payment';
  IF v_n <> 1 THEN
    RAISE EXCEPTION 'settle_sale_payment has % versions here, not one; nothing changed', v_n;
  END IF;
  SELECT prosrc, concat_ws('|', proowner, proacl, provolatile, prosecdef, proconfig, pg_get_function_arguments(oid)) INTO v_src, v_meta FROM pg_proc WHERE oid = v_oid;
  IF position('bill_already_paid (20270259)' IN v_src) > 0 THEN
    RAISE NOTICE 'settle_sale_payment: already has it';
    RETURN;
  END IF;
  -- the code without its comments and without the line of 20270210
  v_code := md5(regexp_replace(regexp_replace(v_src, E'\n *IF COALESCE\\(current_setting\\(''app\\.plan_lock_open''[^\n]*', '', 'g'), '--[^\n]*', '', 'g'));
  IF v_code <> '520276483dd4d762df26def4b9a12a8d' OR length(v_src) - length(replace(v_src, v_was, '')) <> length(v_was) THEN
    RAISE EXCEPTION 'settle_sale_payment is not the body this was written for (%): apply 20270237 and 20270240 first; nothing changed', v_code;
  END IF;
  EXECUTE replace(pg_get_functiondef(v_oid), v_was, v_new);
  IF (SELECT prosrc FROM pg_proc WHERE oid = v_oid) <> replace(v_src, v_was, v_new) THEN
    RAISE EXCEPTION 'settle_sale_payment: more than the one part changed';
  END IF;
  IF (SELECT concat_ws('|', proowner, proacl, provolatile, prosecdef, proconfig, pg_get_function_arguments(oid)) FROM pg_proc WHERE oid = v_oid) IS DISTINCT FROM v_meta THEN
    RAISE EXCEPTION 'settle_sale_payment: owner, grants, settings or signature changed';
  END IF;
END
$patch$;

NOTIFY pgrst, 'reload schema';
