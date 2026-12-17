-- ==============================================================
-- 20270224  Pay runs of one shop save one at a time, and a repeat is refused
-- ==============================================================
-- Before: process_payroll_run is idempotent by run id (same id = the saved run
-- comes back, replayed). Two runs with DIFFERENT ids for the same people and
-- dates (two devices, or a second dialog opened while the first was still
-- saving during a stall) were both costed before either was saved, so neither
-- saw the other, and both paid. The "already paid" warning lives only in the
-- screens (payroll-run's must_confirm_already_paid).
--
-- After, at the top of process_payroll_run (after the sign-in/plan guard):
--   * pg_advisory_xact_lock per shop ('payroll_run:' || tenant): a second run
--     of the same shop waits until the first commits or rolls back.
--   * after the replay check, before anything is written, the screens' rule
--     is checked again on the server, scoped to the same people:
--
--       refuse when p_options.acknowledged_repeat is not true AND some line L
--       of p_items has netPay > 0 and NOT alreadyPaid > 0, AND another saved
--       run r of this shop (not deleted, r.id <> p_run_id) paid the same
--       employee (an item of r with that employeeId and earnedNet, else
--       netPay, > 0) for a period that overlaps p_period (both ends
--       inclusive; a stored period that cannot be read counts as
--       overlapping).
--
--     That is src/lib/payrollPeriods.js needsOverlapConfirmation(items,
--     findOverlapping(period, runs)) -- "some line pays money for days already
--     paid without that payment netted off" -- with the overlapping runs
--     narrowed to those that paid that line's person. It can only refuse where
--     the screens would have asked, or where the data changed after the
--     screen costed the run (the race above): the line's alreadyPaid was
--     worked out before the other run existed.
--
--     Refused: "<names> already has/have pay saved for some of these dates,
--     in a run saved after these figures were worked out. Nothing was paid."
--     HINT "Open the pay run again to see what is still owed. To pay these
--     dates again anyway, confirm the repeat and press again."
--     ERRCODE PT409 (PostgREST answers 409).
--   * Web and phone send p_options.acknowledged_repeat = true only after the
--     person confirmed the existing "already paid" warning.
--
-- Helpers (invoker, IMMUTABLE, no table access, not callable by clients):
--   _payroll_period_window(text) daterange: 'YYYY-MM' -> the month,
--     'YYYY-MM-DD/YYYY-MM-DD' -> those days (reversed tolerated), else NULL.
--   _payroll_num(jsonb) numeric: a JSON number or numeric string, else 0.
--
-- Not changed: the pay calculation, advance recovery, the replay check, the
-- signature (no new overload), grants, SECURITY DEFINER, search_path. No
-- trigger is added (restore never calls this RPC; app.restoring untouched).
--
-- Atomic: one DO statement. Undo: supabase/tests/payroll_run_one_at_a_time_undo.sql
-- DEV before: md5(prosrc) ea4d80518f29b10c6f9293c268d9a1c2

DO $mig$
DECLARE
  v_def text;
  v_src text;
BEGIN
  PERFORM set_config('lock_timeout', '10s', true);

  IF to_regprocedure('public._payroll_period_window(text)') IS NOT NULL THEN
    RAISE EXCEPTION '20270224: already applied (_payroll_period_window exists)';
  END IF;
  IF (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = 'process_payroll_run') <> 1 THEN
    RAISE EXCEPTION '20270224: expected exactly one process_payroll_run';
  END IF;

  EXECUTE $ddl$
    CREATE FUNCTION pg_temp.pr_swap(p_src text, p_from text, p_to text, p_what text)
    RETURNS text LANGUAGE plpgsql AS $f$
    DECLARE v_n int := (length(p_src) - length(replace(p_src, p_from, ''))) / length(p_from);
    BEGIN
      IF v_n <> 1 THEN
        RAISE EXCEPTION '20270224: anchor "%" found % times', p_what, v_n;
      END IF;
      RETURN replace(p_src, p_from, p_to);
    END $f$
  $ddl$;

  -- ── Helpers ──────────────────────────────────────────────────────────────
  EXECUTE $ddl$
    CREATE FUNCTION public._payroll_period_window(p_period text)
    RETURNS daterange
    LANGUAGE plpgsql
    IMMUTABLE
    SET search_path TO 'public'
    AS $function$
    -- payroll_repeat_guard (20270224): src/lib/payrollPeriods.js parsePeriod, as an inclusive range.
    DECLARE s text := btrim(coalesce(p_period, '')); f date; t date; m text[];
    BEGIN
      IF position('/' IN s) > 0 THEN
        BEGIN
          f := split_part(s, '/', 1)::date;
          t := split_part(s, '/', 2)::date;
        EXCEPTION WHEN others THEN
          RETURN NULL;
        END;
        IF f IS NULL OR t IS NULL THEN RETURN NULL; END IF;
        RETURN daterange(least(f, t), greatest(f, t), '[]');
      END IF;
      m := regexp_match(s, '^(\d{4})-(\d{2})$');
      IF m IS NULL OR m[2]::int NOT BETWEEN 1 AND 12 THEN RETURN NULL; END IF;
      f := make_date(m[1]::int, m[2]::int, 1);
      RETURN daterange(f, (f + interval '1 month - 1 day')::date, '[]');
    END
    $function$
  $ddl$;
  REVOKE ALL ON FUNCTION public._payroll_period_window(text) FROM PUBLIC, anon, authenticated;

  EXECUTE $ddl$
    CREATE FUNCTION public._payroll_num(p jsonb)
    RETURNS numeric
    LANGUAGE sql
    IMMUTABLE
    SET search_path TO 'public'
    AS $function$
    -- payroll_repeat_guard (20270224): Number(x) of a pay line field; anything else 0.
      SELECT CASE
        WHEN jsonb_typeof(p) = 'number' THEN (p #>> '{}')::numeric
        WHEN jsonb_typeof(p) = 'string' AND btrim(p #>> '{}') ~ '^-?[0-9]+(\.[0-9]+)?$' THEN btrim(p #>> '{}')::numeric
        ELSE 0
      END
    $function$
  $ddl$;
  REVOKE ALL ON FUNCTION public._payroll_num(jsonb) FROM PUBLIC, anon, authenticated;

  -- ── process_payroll_run ──────────────────────────────────────────────────
  v_def := pg_get_functiondef('public.process_payroll_run'::regproc);
  v_def := pg_temp.pr_swap(v_def,
    E'  a           record;\nBEGIN\n',
    E'  a           record;\n'
    '  v_repeat    text;     -- payroll_repeat_guard (20270224)\n'
    '  v_repeat_n  integer;  -- payroll_repeat_guard (20270224)\n'
    'BEGIN\n',
    'declare block end');
  v_def := pg_temp.pr_swap(v_def,
    E'  PERFORM public._payroll_run_guard(p_tenant_id);\n',
    E'  PERFORM public._payroll_run_guard(p_tenant_id);\n'
    '  -- payroll_repeat_guard (20270224): one pay run of this shop at a time; a second waits for the first to commit.\n'
    '  PERFORM pg_advisory_xact_lock(hashtextextended(''payroll_run:'' || p_tenant_id::text, 0));\n',
    'run guard');
  v_def := pg_temp.pr_swap(v_def,
    E'  -- advance: work out each person''s recovery BEFORE anything is written. The\n',
    E'  -- payroll_repeat_guard (20270224): the screens'' "already paid" rule again, under the lock, for the same\n'
    '  -- people: a line paying money for days another saved run already paid them, not netted off.\n'
    '  IF coalesce(v_opts ->> ''acknowledged_repeat'', '''') <> ''true'' THEN\n'
    '    SELECT string_agg(DISTINCT coalesce(nullif(btrim(l ->> ''employeeName''), ''''), l ->> ''employeeId''), '', ''),\n'
    '           count(DISTINCT l ->> ''employeeId'')\n'
    '      INTO v_repeat, v_repeat_n\n'
    '      FROM jsonb_array_elements(p_items) AS l\n'
    '     WHERE public._payroll_num(l -> ''netPay'') > 0\n'
    '       AND NOT public._payroll_num(l -> ''alreadyPaid'') > 0\n'
    '       AND EXISTS (\n'
    '         SELECT 1\n'
    '           FROM public.payroll r,\n'
    '                jsonb_array_elements(CASE WHEN jsonb_typeof(r.items) = ''array'' THEN r.items ELSE ''[]''::jsonb END) AS e\n'
    '          WHERE r.tenant_id = p_tenant_id AND r.deleted_at IS NULL AND r.id <> p_run_id\n'
    '            AND e ->> ''employeeId'' = l ->> ''employeeId''\n'
    '            AND public._payroll_num(coalesce(e -> ''earnedNet'', e -> ''netPay'')) > 0\n'
    '            AND (public._payroll_period_window(r.period) IS NULL\n'
    '                 OR public._payroll_period_window(r.period) && public._payroll_period_window(p_period)));\n'
    '    IF v_repeat_n > 0 THEN\n'
    '      RAISE EXCEPTION USING\n'
    '        MESSAGE = format(''%s already %s pay saved for some of these dates, in a run saved after these figures were worked out. Nothing was paid.'',\n'
    '                         v_repeat, CASE WHEN v_repeat_n > 1 THEN ''have'' ELSE ''has'' END),\n'
    '        HINT = ''Open the pay run again to see what is still owed. To pay these dates again anyway, confirm the repeat and press again.'',\n'
    '        ERRCODE = ''PT409'';\n'
    '    END IF;\n'
    '  END IF;\n'
    '\n'
    '  -- advance: work out each person''s recovery BEFORE anything is written. The\n',
    'advance recovery comment');
  EXECUTE v_def;

  -- ── Self-check ────────────────────────────────────────────────────────────
  SELECT prosrc INTO v_src FROM pg_proc WHERE oid = 'public.process_payroll_run'::regproc;
  IF position('pg_advisory_xact_lock(hashtextextended(''payroll_run:''' IN v_src) = 0
     OR position('acknowledged_repeat' IN v_src) = 0 THEN
    RAISE EXCEPTION '20270224 self-check: process_payroll_run has no lock or no repeat check';
  END IF;
  IF position('pg_advisory_xact_lock' IN v_src) > position('acknowledged_repeat' IN v_src)
     OR position('SELECT * INTO v_existing FROM public.payroll WHERE id = p_run_id;' IN v_src) > position('acknowledged_repeat' IN v_src)
     OR position('acknowledged_repeat' IN v_src) > position('INSERT INTO public.payroll (' IN v_src) THEN
    RAISE EXCEPTION '20270224 self-check: lock, replay check and repeat check are out of order';
  END IF;
  IF (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = 'process_payroll_run') <> 1 THEN
    RAISE EXCEPTION '20270224 self-check: an overload appeared';
  END IF;

  DROP FUNCTION pg_temp.pr_swap(text, text, text, text);
END
$mig$;
