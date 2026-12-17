-- ==============================================================
-- UNDO the demo-shop EMI repair (pay_loan_emi_repair_demo.sql)
-- ==============================================================
-- Puts back exactly what the snapshots hold, in one statement:
--   * the EMI journals the repair wrote for the old rows are dropped;
--   * the interest expenses get their old payment method AND updated_at;
--   * the removed EXPENSE cash rows come back with their own ids;
--   * the interest journals come back as they were (same ids and lines).
-- Rows go back with the triggers standing aside (app.restoring) and the
-- updated_at trigger on expenses switched off for that one update.
-- Drops the snapshot tables at the end.

DO $undo$
DECLARE
  v_tenant uuid := '3d666d92-f5b4-44c3-a811-270557ad2fc6';
  v_row record;
  v_n int;
BEGIN
  PERFORM set_config('lock_timeout', '10s', true);
  IF to_regclass('public._repair_20270220_txn') IS NULL THEN
    RAISE EXCEPTION 'undo: the repair was not run (no snapshot tables)';
  END IF;

  -- GL: the repair's journals out (old EMI rows, re-posted interest)
  FOR v_row IN SELECT id FROM public._repair_20270220_emi LOOP
    PERFORM public.gl_drop_source_journal(v_tenant, 'LOAN_EMI', v_row.id);
  END LOOP;
  FOR v_row IN SELECT id FROM public._repair_20270220_exp LOOP
    PERFORM public.gl_drop_source_journal(v_tenant, 'EXPENSE', v_row.id);
  END LOOP;

  -- rows back exactly, triggers standing aside. A restore flag would be
  -- written by the plan lock (lock line) for a locked shop: say it is noted.
  PERFORM set_config('app.restoring', 'on', true);
  PERFORM set_config('plan_lock.restore_noted', '1', true);
  ALTER TABLE public.expenses DISABLE TRIGGER trg_set_updated_at;
  UPDATE public.expenses e SET payment_method = s.payment_method, updated_at = s.updated_at
    FROM public._repair_20270220_exp s
   WHERE e.id = s.id AND e.tenant_id = v_tenant;
  ALTER TABLE public.expenses ENABLE TRIGGER trg_set_updated_at;
  INSERT INTO public.account_transactions SELECT * FROM public._repair_20270220_txn;
  INSERT INTO public.gl_journals SELECT * FROM public._repair_20270220_glj;
  INSERT INTO public.gl_lines SELECT * FROM public._repair_20270220_gll;
  PERFORM set_config('app.restoring', '', true);

  SELECT count(*) INTO v_n FROM public.account_transactions
   WHERE tenant_id = v_tenant AND ref_type = 'EXPENSE' AND ref_id IN (SELECT id FROM public._repair_20270220_exp);
  IF v_n <> (SELECT count(*) FROM public._repair_20270220_txn) THEN
    RAISE EXCEPTION 'undo self-check: % cash rows, want %', v_n, (SELECT count(*) FROM public._repair_20270220_txn);
  END IF;
  IF EXISTS (SELECT 1 FROM public.gl_journals WHERE tenant_id = v_tenant AND reference_type = 'LOAN_EMI'
              AND reference_id IN (SELECT id FROM public._repair_20270220_emi)) THEN
    RAISE EXCEPTION 'undo self-check: EMI journals left';
  END IF;

  DROP TABLE public._repair_20270220_pairs, public._repair_20270220_emi, public._repair_20270220_exp,
             public._repair_20270220_txn, public._repair_20270220_glj, public._repair_20270220_gll;
END
$undo$;
