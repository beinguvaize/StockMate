-- settle_sale_payment refuses a voided or deleted bill (BILL_NOT_LIVE)
-- ====================================================================
-- Record payment on one bill took money for a voided or deleted bill: the paid
-- amount went up, the payment status went from VOIDED to PAID or PARTIAL, and
-- on a voided cash, UPI or bank bill the cash book got a row the client's
-- account knows nothing of. settle_client_payment has always refused it.
--
-- After: the same refusal here (SQLSTATE 22023, HINT BILL_NOT_LIVE), decided
-- on the row already locked FOR UPDATE, so a void that races the payment is
-- either finished and seen, or waits for the payment. Nothing is written, and
-- the op id is not used up. A resend of a payment made BEFORE the void is
-- still answered as recorded (duplicate: true). Live bills: not one step
-- changes.
--
-- Only the body changes: same signature, owner, grants, VOLATILE, SECURITY
-- DEFINER and search_path, checked below. The restore guard (app.restoring) is
-- in the triggers and is not touched. No row is written or repaired.
--
-- Stands on 20270132 + 20270141 (the body's md5 is checked first).
-- Test: supabase/tests/bill_payment_refuses_voided_local.sh (local Postgres 17)
-- Undo: supabase/tests/bill_payment_refuses_voided_undo.sql

DO $m$
DECLARE
  r record;  a record;  v_def text;  v_new text;
BEGIN
  PERFORM set_config('lock_timeout', '10s', true);
  IF (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = 'settle_sale_payment') <> 1 THEN
    RAISE EXCEPTION '20270257: settle_sale_payment must have exactly one version; not changed';
  END IF;
  SELECT oid, prosrc, provolatile, prosecdef, proconfig, proacl::text AS acl, proowner INTO r
    FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = 'settle_sale_payment';
  IF md5(r.prosrc) = 'c5ff23bb09150705bbe6f4fa05bbeaa7' THEN
    RAISE NOTICE '20270257: already done';
    RETURN;
  END IF;
  IF md5(r.prosrc) <> '4568aea7b8dddd7ddde805e46d2dda2d' THEN
    RAISE EXCEPTION '20270257: settle_sale_payment is not the version expected (md5 %); not changed', md5(r.prosrc);
  END IF;

  v_new := r.prosrc;
  v_new := replace(v_new, $t$  -- The replay the receipt's trigger runs is the only writer of the bill's
$t$, $t$  -- A voided or deleted bill takes no money, as settle_client_payment has it.
  -- The row is locked above, so a void that was under way has finished and is
  -- seen here. After the resend answer: a payment made before the void is
  -- still answered as recorded. The refusal gives the op id back.
  IF v_sale.deleted_at IS NOT NULL OR v_sale.voided_at IS NOT NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = format('Bill %s was voided or deleted, so a payment cannot be recorded on it.', p_sale_id),
      HINT = 'BILL_NOT_LIVE';
  END IF;

  -- The replay the receipt's trigger runs is the only writer of the bill's
$t$);
  v_new := replace(v_new, $t$  -- A walk-in bill (no client record), or a voided / deleted one: as before.
$t$, $t$  -- A walk-in bill (no client record): as before.
$t$);
  v_new := replace(v_new, $t$-- collections_are_receipts (20270132)
$t$, $t$-- bill_payment_refuses_voided (20270257)
-- collections_are_receipts (20270132)
$t$);
  IF md5(v_new) <> 'c5ff23bb09150705bbe6f4fa05bbeaa7' THEN
    RAISE EXCEPTION '20270257: the new body is not the one tested (md5 %); not changed', md5(v_new);
  END IF;
  v_def := pg_get_functiondef(r.oid);
  EXECUTE replace(v_def, r.prosrc, v_new);

  SELECT oid, prosrc, provolatile, prosecdef, proconfig, proacl::text AS acl, proowner INTO a
    FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = 'settle_sale_payment';
  IF md5(a.prosrc) <> 'c5ff23bb09150705bbe6f4fa05bbeaa7'
     OR (a.oid, a.provolatile, a.prosecdef, a.proconfig, a.acl, a.proowner)
        IS DISTINCT FROM (r.oid, r.provolatile, r.prosecdef, r.proconfig, r.acl, r.proowner) THEN
    RAISE EXCEPTION '20270257: the body, settings or grants are not as expected; not changed';
  END IF;
END
$m$;
