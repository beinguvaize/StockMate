-- ==============================================================
-- UNDO 20270224 payroll_run_one_at_a_time (exact reverse; one statement)
-- ==============================================================
-- Reverse anchor swaps on process_payroll_run (back to md5(prosrc)
-- ea4d80518f29b10c6f9293c268d9a1c2 on DEV), then the two helpers are dropped.
-- No rows were written by 20270224, so nothing else to decide.

DO $undo$
DECLARE
  v_def text;
BEGIN
  PERFORM set_config('lock_timeout', '10s', true);
  -- 20270231 edits the repeat check this undo removes: undo it first.
  IF EXISTS (SELECT 1 FROM pg_proc WHERE oid = 'public.process_payroll_run'::regproc AND prosrc LIKE '%20270231%') THEN
    RAISE EXCEPTION 'undo 20270224: 20270231 is applied; undo it first (payroll_guard_base_pay_undo.sql)';
  END IF;

  EXECUTE $ddl$
    CREATE FUNCTION pg_temp.pr_unswap(p_src text, p_from text, p_to text, p_what text)
    RETURNS text LANGUAGE plpgsql AS $f$
    DECLARE v_n int := (length(p_src) - length(replace(p_src, p_from, ''))) / length(p_from);
    BEGIN
      IF v_n <> 1 THEN
        RAISE EXCEPTION 'undo 20270224: anchor "%" found % times', p_what, v_n;
      END IF;
      RETURN replace(p_src, p_from, p_to);
    END $f$
  $ddl$;

  v_def := pg_get_functiondef('public.process_payroll_run'::regproc);
  v_def := pg_temp.pr_unswap(v_def,
    E'  -- payroll_repeat_guard (20270224): refuse only what the screen did not see. A client that sends\n'
    '  -- p_options.seen_run_ids (every live run its costing read) is refused when another live run, not in\n'
    '  -- that list, paid one of these people for overlapping dates. No list (an older app): no check.\n'
    '  IF jsonb_typeof(v_opts -> ''seen_run_ids'') = ''array'' THEN\n'
    '    SELECT string_agg(DISTINCT coalesce(nullif(btrim(l ->> ''employeeName''), ''''), l ->> ''employeeId''), '', ''),\n'
    '           count(DISTINCT l ->> ''employeeId'')\n'
    '      INTO v_repeat, v_repeat_n\n'
    '      FROM jsonb_array_elements(p_items) AS l\n'
    '     WHERE public._payroll_num(l -> ''netPay'') > 0\n'
    '       AND EXISTS (\n'
    '         SELECT 1\n'
    '           FROM public.payroll r,\n'
    '                jsonb_array_elements(CASE WHEN jsonb_typeof(r.items) = ''array'' THEN r.items ELSE ''[]''::jsonb END) AS e\n'
    '          WHERE r.tenant_id = p_tenant_id AND r.deleted_at IS NULL AND r.id <> p_run_id\n'
    '            AND NOT ((v_opts -> ''seen_run_ids'') ? r.id)\n'
    '            AND e ->> ''employeeId'' = l ->> ''employeeId''\n'
    '            AND public._payroll_num(coalesce(e -> ''earnedNet'', e -> ''netPay'')) > 0\n'
    '            AND (public._payroll_period_window(r.period) IS NULL\n'
    '                 OR public._payroll_period_window(p_period) IS NULL\n'
    '                 OR public._payroll_period_window(r.period) && public._payroll_period_window(p_period)));\n'
    '    IF v_repeat_n > 0 THEN\n'
    '      RAISE EXCEPTION USING\n'
    '        MESSAGE = format(''%s already %s pay saved for some of these dates, in a run saved after these figures were worked out. Nothing was paid.'',\n'
    '                         v_repeat, CASE WHEN v_repeat_n > 1 THEN ''have'' ELSE ''has'' END),\n'
    '        HINT = ''The figures have been worked out again with that run counted. Check them, then pay what is still owed.'',\n'
    '        ERRCODE = ''PT409'';\n'
    '    END IF;\n'
    '  END IF;\n'
    '\n'
    '  -- advance: work out each person''s recovery BEFORE anything is written. The\n',
    E'  -- advance: work out each person''s recovery BEFORE anything is written. The\n',
    'advance recovery comment');
  v_def := pg_temp.pr_unswap(v_def,
    E'  PERFORM public._payroll_run_guard(p_tenant_id);\n'
    '  -- payroll_repeat_guard (20270224): one pay run of this shop at a time; a second waits for the first to commit.\n'
    '  PERFORM pg_advisory_xact_lock(hashtextextended(''payroll_run:'' || p_tenant_id::text, 0));\n',
    E'  PERFORM public._payroll_run_guard(p_tenant_id);\n',
    'run guard');
  v_def := pg_temp.pr_unswap(v_def,
    E'  a           record;\n'
    '  v_repeat    text;     -- payroll_repeat_guard (20270224)\n'
    '  v_repeat_n  integer;  -- payroll_repeat_guard (20270224)\n'
    'BEGIN\n',
    E'  a           record;\nBEGIN\n',
    'declare block end');
  EXECUTE v_def;

  DROP FUNCTION public._payroll_period_window(text);
  DROP FUNCTION public._payroll_num(jsonb);

  IF EXISTS (SELECT 1 FROM pg_proc WHERE pronamespace = 'public'::regnamespace
              AND proname = 'process_payroll_run' AND prosrc LIKE '%20270224%') THEN
    RAISE EXCEPTION 'undo 20270224: process_payroll_run still carries 20270224';
  END IF;

  DROP FUNCTION pg_temp.pr_unswap(text, text, text, text);
END
$undo$;
