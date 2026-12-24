-- UNDO 20270257: settle_sale_payment as it was (20270132 + 20270141)
DO $undo$
DECLARE
  r record;  a record;  v_def text;  v_new text;
BEGIN
  PERFORM set_config('lock_timeout', '10s', true);
  IF (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = 'settle_sale_payment') <> 1 THEN
    RAISE EXCEPTION 'undo 20270257: settle_sale_payment must have exactly one version; not changed';
  END IF;
  SELECT oid, prosrc, provolatile, prosecdef, proconfig, proacl::text AS acl, proowner INTO r
    FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = 'settle_sale_payment';
  IF md5(r.prosrc) = '4568aea7b8dddd7ddde805e46d2dda2d' THEN
    RAISE NOTICE 'undo 20270257: already done';
    RETURN;
  END IF;
  IF md5(r.prosrc) <> 'c5ff23bb09150705bbe6f4fa05bbeaa7' THEN
    RAISE EXCEPTION 'undo 20270257: settle_sale_payment is not the version expected (md5 %); not changed', md5(r.prosrc);
  END IF;

  v_new := r.prosrc;
  v_new := replace(v_new, $t$  -- A voided or deleted bill takes no money, as settle_client_payment has it.
  -- The row is locked above, so a void that was under way has finished and is
  -- seen here. After the resend answer: a payment made before the void is
  -- still answered as recorded. The refusal gives the op id back.
  IF v_sale.deleted_at IS NOT NULL OR v_sale.voided_at IS NOT NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = format('Bill %s was voided or deleted, so a payment cannot be recorded on it.', p_sale_id),
      HINT = 'BILL_NOT_LIVE';
  END IF;

$t$, $t$$t$);
  v_new := replace(v_new, $t$  -- A walk-in bill (no client record): as before.
$t$, $t$  -- A walk-in bill (no client record), or a voided / deleted one: as before.
$t$);
  v_new := replace(v_new, $t$-- bill_payment_refuses_voided (20270257)
-- collections_are_receipts (20270132)
$t$, $t$-- collections_are_receipts (20270132)
$t$);
  IF md5(v_new) <> '4568aea7b8dddd7ddde805e46d2dda2d' THEN
    RAISE EXCEPTION 'undo 20270257: the new body is not the one tested (md5 %); not changed', md5(v_new);
  END IF;
  v_def := pg_get_functiondef(r.oid);
  EXECUTE replace(v_def, r.prosrc, v_new);

  SELECT oid, prosrc, provolatile, prosecdef, proconfig, proacl::text AS acl, proowner INTO a
    FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = 'settle_sale_payment';
  IF md5(a.prosrc) <> '4568aea7b8dddd7ddde805e46d2dda2d'
     OR (a.oid, a.provolatile, a.prosecdef, a.proconfig, a.acl, a.proowner)
        IS DISTINCT FROM (r.oid, r.provolatile, r.prosecdef, r.proconfig, r.acl, r.proowner) THEN
    RAISE EXCEPTION 'undo 20270257: the body, settings or grants are not as expected; not changed';
  END IF;
END
$undo$;
