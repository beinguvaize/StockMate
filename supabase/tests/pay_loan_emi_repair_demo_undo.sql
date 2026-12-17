-- ==============================================================
-- UNDO the demo-shop EMI repair (pay_loan_emi_repair_demo.sql)
-- ==============================================================
-- Puts back exactly what the snapshots hold: the removed cash rows, the
-- interest expenses' payment method, and drops the EMI journals it posted.
-- The interest journals are re-posted from the restored method (Cr 1000
-- again). Drops the snapshot tables at the end. One transaction.

SET lock_timeout = '10s';
BEGIN;

DO $undo$
DECLARE
  v_tenant uuid := '3d666d92-f5b4-44c3-a811-270557ad2fc6';
  v_n int;
BEGIN
  IF to_regclass('public._repair_20270220_txn') IS NULL THEN
    RAISE EXCEPTION 'undo: the repair was not run (no snapshot tables)';
  END IF;

  -- the EMI journals the repair posted
  DELETE FROM public.gl_journals
   WHERE tenant_id = v_tenant AND reference_type = 'LOAN_EMI'
     AND reference_id IN (SELECT id FROM public._repair_20270220_emi);

  -- rows and methods back exactly, with the triggers standing aside
  PERFORM set_config('app.restoring', 'on', true);
  INSERT INTO public.account_transactions SELECT * FROM public._repair_20270220_txn;
  UPDATE public.expenses e SET payment_method = s.payment_method
    FROM public._repair_20270220_exp s
   WHERE e.id = s.id AND e.tenant_id = v_tenant;
  PERFORM set_config('app.restoring', '', true);

  -- re-post the interest journals from the restored method (Cr 1000). The
  -- method, amount and date are unchanged, so no cash row is added.
  UPDATE public.expenses SET note = note
   WHERE tenant_id = v_tenant AND id IN (SELECT id FROM public._repair_20270220_exp);

  SELECT count(*) INTO v_n FROM public.account_transactions
   WHERE tenant_id = v_tenant AND ref_type = 'EXPENSE' AND ref_id IN (SELECT id FROM public._repair_20270220_exp);
  IF v_n <> (SELECT count(*) FROM public._repair_20270220_txn) THEN
    RAISE EXCEPTION 'undo self-check: % cash rows, want %', v_n, (SELECT count(*) FROM public._repair_20270220_txn);
  END IF;

  DROP TABLE public._repair_20270220_txn, public._repair_20270220_exp, public._repair_20270220_emi;
END
$undo$;

COMMIT;
