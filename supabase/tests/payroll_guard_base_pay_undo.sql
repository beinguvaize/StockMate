-- ==============================================================
-- UNDO 20270231 (exact reverse of every anchor swap; one statement)
-- ==============================================================
DO $undo$
DECLARE
  v_def text;
BEGIN
  PERFORM set_config('lock_timeout', '10s', true);

  EXECUTE $ddl$
    CREATE FUNCTION pg_temp.sw_20270231(p_src text, p_from text, p_to text, p_what text)
    RETURNS text LANGUAGE plpgsql AS $f$
    DECLARE v_n int := (length(p_src) - length(replace(p_src, p_from, ''))) / length(p_from);
    BEGIN
      IF v_n <> 1 THEN
        RAISE EXCEPTION 'undo 20270231: anchor "%" found % times', p_what, v_n;
      END IF;
      RETURN replace(p_src, p_from, p_to);
    END $f$
  $ddl$;

  v_def := pg_get_functiondef('public.process_payroll_run'::regproc);
  v_def := pg_temp.sw_20270231(v_def,
    E'            -- payroll_guard_base_pay (20270231): pay all deducted still paid the days.\n            AND (public._payroll_num(e -> ''basePay'') > 0\n                 OR public._payroll_num(e -> ''earnedNet'') > 0\n                 OR public._payroll_num(e -> ''netPay'') > 0)\n',
    E'            AND public._payroll_num(coalesce(e -> ''earnedNet'', e -> ''netPay'')) > 0\n',
    'guard line');
  EXECUTE v_def;

  v_def := pg_get_functiondef('public.process_payroll_run'::regproc);
  v_def := pg_temp.sw_20270231(v_def,
    E'     -- payroll_guard_base_pay (20270231): the new line too, by the same rule.\n     WHERE (public._payroll_num(l -> ''basePay'') > 0\n            OR public._payroll_num(l -> ''earnedNet'') > 0\n            OR public._payroll_num(l -> ''netPay'') > 0)\n       AND EXISTS (\n',
    E'     WHERE public._payroll_num(l -> ''netPay'') > 0\n       AND EXISTS (\n',
    'new line');
  EXECUTE v_def;

  DROP FUNCTION pg_temp.sw_20270231(text, text, text, text);

  IF EXISTS (SELECT 1 FROM pg_proc WHERE pronamespace = 'public'::regnamespace
              AND proname IN ('process_payroll_run') AND prosrc LIKE '%20270231%') THEN
    RAISE EXCEPTION 'undo 20270231: a body still carries 20270231';
  END IF;
END
$undo$;
