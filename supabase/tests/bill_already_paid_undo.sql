-- UNDO 20270259: settle_sale_payment as 20270257 left it
DO $undo$
DECLARE
  r record;  a record;  v_def text;  v_new text;
BEGIN
  PERFORM set_config('lock_timeout', '10s', true);
  IF (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = 'settle_sale_payment') <> 1 THEN
    RAISE EXCEPTION 'undo 20270259: settle_sale_payment must have exactly one version; not changed';
  END IF;
  SELECT oid, prosrc, provolatile, prosecdef, proconfig, proacl::text AS acl, proowner INTO r
    FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = 'settle_sale_payment';
  IF md5(r.prosrc) = 'c5ff23bb09150705bbe6f4fa05bbeaa7' THEN
    RAISE NOTICE 'undo 20270259: already done';
    RETURN;
  END IF;
  IF md5(r.prosrc) <> 'cd71db6be0c976708e8634eced0b2ca5' THEN
    RAISE EXCEPTION 'undo 20270259: settle_sale_payment is not the version expected (md5 %); not changed', md5(r.prosrc);
  END IF;

  v_new := r.prosrc;
  v_new := replace(v_new, $t$    v_paid := v_total;
  END IF;
  v_take := v_paid - (v_total - v_due);

  v_status := CASE
$t$, $t$    v_paid := v_total;
  END IF;

  v_status := CASE
$t$);
  v_new := replace(v_new, $t$    'status',      v_status,
    'method',      v_method,
    'recorded',    v_take
  );
END;
$t$, $t$    'status',      v_status,
    'method',      v_method
  );
END;
$t$);
  v_new := replace(v_new, $t$    v_take := LEAST(ROUND(p_amount::numeric, 2), v_due);
$t$, $t$    v_take := LEAST(ROUND(p_amount::numeric, 2),
                    GREATEST(0, v_total - ROUND(COALESCE(v_sale."paidAmount", 0)::numeric, 2)));
    -- A settled non-credit bill (PAID, COMPLETED, a legacy cash sale) that
    -- no receipt touches: the replay never puts receipt money on it, so
    -- there is nothing to take.
    IF v_pinned
       AND UPPER(COALESCE(v_sale."paymentStatus", '')) NOT IN ('UNPAID','PARTIAL','PENDING','CREDIT')
       AND COALESCE(v_sale.receipt_paid, 0) = 0 THEN
      v_take := 0;
    END IF;
$t$);
  v_new := replace(v_new, $t$  -- What this bill still owes, on the row locked above. Nothing: refused, so
  -- the money in the cashier's hand is never answered as taken. After the
  -- resend answer: a retry of a payment that landed is still a duplicate. The
  -- refusal gives the op id back.
  v_due := v_total - ROUND(COALESCE(v_sale."paidAmount", 0)::numeric, 2);
  -- A settled non-credit bill (PAID, COMPLETED, a legacy cash sale) that no
  -- receipt touches: the replay never puts receipt money on it, so there is
  -- nothing to take.
  IF v_pinned
     AND UPPER(COALESCE(v_sale."paymentStatus", '')) NOT IN ('UNPAID','PARTIAL','PENDING','CREDIT')
     AND COALESCE(v_sale.receipt_paid, 0) = 0 THEN
    v_due := 0;
  END IF;
  IF v_due <= 0 THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = format('Bill %s is already paid in full, so this payment was not recorded.', p_sale_id),
      HINT = 'BILL_ALREADY_PAID';
  END IF;

  -- The replay the receipt's trigger runs is the only writer of the bill's
$t$, $t$  -- The replay the receipt's trigger runs is the only writer of the bill's
$t$);
  v_new := replace(v_new, $t$  v_take   numeric := 0;
  v_due    numeric;
$t$, $t$  v_take   numeric := 0;
$t$);
  v_new := replace(v_new, $t$-- bill_already_paid (20270259)
-- bill_payment_refuses_voided (20270257)
$t$, $t$-- bill_payment_refuses_voided (20270257)
$t$);
  IF md5(v_new) <> 'c5ff23bb09150705bbe6f4fa05bbeaa7' THEN
    RAISE EXCEPTION 'undo 20270259: the new body is not the one tested (md5 %); not changed', md5(v_new);
  END IF;
  v_def := pg_get_functiondef(r.oid);
  EXECUTE replace(v_def, r.prosrc, v_new);

  SELECT oid, prosrc, provolatile, prosecdef, proconfig, proacl::text AS acl, proowner INTO a
    FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = 'settle_sale_payment';
  IF md5(a.prosrc) <> 'c5ff23bb09150705bbe6f4fa05bbeaa7'
     OR (a.oid, a.provolatile, a.prosecdef, a.proconfig, a.acl, a.proowner)
        IS DISTINCT FROM (r.oid, r.provolatile, r.prosecdef, r.proconfig, r.acl, r.proowner) THEN
    RAISE EXCEPTION 'undo 20270259: the body, settings or grants are not as expected; not changed';
  END IF;
END
$undo$;
