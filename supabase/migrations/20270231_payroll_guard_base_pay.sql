-- ==============================================================
-- 20270231  Repeat guard: a line whose pay was all deducted still paid the days
-- ==============================================================
-- 20270224's repeat guard (process_payroll_run, seen_run_ids) counted an
-- earlier live run's line only when coalesce(earnedNet, netPay) > 0. A line
-- whose pay was eaten entirely by deductions, statutory or an advance
-- recovery (earnedNet 0, basePay > 0) still settled those days, yet an
-- unseen run could pay them again without PT409.
--
-- Now a line counts when basePay > 0 OR earnedNet > 0 OR netPay > 0:
-- an earlier live run's line, and the new run's own line (a new line whose
-- pay is all deducted still records those days, so an unseen overlapping
-- run refuses it too). Only the refusal changes: no amount, no stored field, no
-- fingerprint; seen_run_ids works as before (a seen run never blocks; no
-- list = an older client, no check). A line at 0 throughout (basePay 0)
-- still does not block (20270224 check 10).
-- Needs 20270224. Atomic; a second apply is refused.
-- Undo: supabase/tests/payroll_guard_base_pay_undo.sql (before 20270224's undo).

DO $mig$
DECLARE
  v_def text;
BEGIN
  PERFORM set_config('lock_timeout', '10s', true);
  IF EXISTS (SELECT 1 FROM pg_proc WHERE pronamespace = 'public'::regnamespace
              AND proname IN ('process_payroll_run') AND prosrc LIKE '%20270231%') THEN
    RAISE EXCEPTION '20270231: already applied';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_proc WHERE oid = 'public.process_payroll_run'::regproc AND prosrc LIKE '%20270224%') THEN
    RAISE EXCEPTION '20270231: needs 20270224 applied first';
  END IF;
  EXECUTE $ddl$
    CREATE FUNCTION pg_temp.sw_20270231(p_src text, p_from text, p_to text, p_what text)
    RETURNS text LANGUAGE plpgsql AS $f$
    DECLARE v_n int := (length(p_src) - length(replace(p_src, p_from, ''))) / length(p_from);
    BEGIN
      IF v_n <> 1 THEN
        RAISE EXCEPTION '20270231: anchor "%" found % times', p_what, v_n;
      END IF;
      RETURN replace(p_src, p_from, p_to);
    END $f$
  $ddl$;

  v_def := pg_get_functiondef('public.process_payroll_run'::regproc);
  v_def := pg_temp.sw_20270231(v_def,
    E'     WHERE public._payroll_num(l -> ''netPay'') > 0\n       AND EXISTS (\n',
    E'     -- payroll_guard_base_pay (20270231): the new line too, by the same rule.\n     WHERE (public._payroll_num(l -> ''basePay'') > 0\n            OR public._payroll_num(l -> ''earnedNet'') > 0\n            OR public._payroll_num(l -> ''netPay'') > 0)\n       AND EXISTS (\n',
    'new line');
  EXECUTE v_def;

  v_def := pg_get_functiondef('public.process_payroll_run'::regproc);
  v_def := pg_temp.sw_20270231(v_def,
    E'            AND public._payroll_num(coalesce(e -> ''earnedNet'', e -> ''netPay'')) > 0\n',
    E'            -- payroll_guard_base_pay (20270231): pay all deducted still paid the days.\n            AND (public._payroll_num(e -> ''basePay'') > 0\n                 OR public._payroll_num(e -> ''earnedNet'') > 0\n                 OR public._payroll_num(e -> ''netPay'') > 0)\n',
    'guard line');
  EXECUTE v_def;

  DROP FUNCTION pg_temp.sw_20270231(text, text, text, text);

  IF (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace
       AND proname IN ('process_payroll_run') AND prosrc LIKE '%20270231%') <> 1 THEN
    RAISE EXCEPTION '20270231: self-check failed';
  END IF;
END
$mig$;
