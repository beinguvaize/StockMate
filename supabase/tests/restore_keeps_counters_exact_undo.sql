-- UNDO 20270239 (exact reverse: the counter merge updates every row again)
DO $undo$
DECLARE
  v_def text := pg_get_functiondef('public._restore_from(uuid,uuid,text)'::regprocedure);
  v_old text := E'  DO UPDATE SET last_number = GREATEST(ic.last_number, EXCLUDED.last_number);\n';
  v_new text := E'  DO UPDATE SET last_number = EXCLUDED.last_number\n'
             || E'   -- 20270239: only a counter that moved on after the backup is touched\n'
             || E'   WHERE EXCLUDED.last_number > ic.last_number;\n';
BEGIN
  PERFORM set_config('lock_timeout', '10s', true);
  IF (length(v_def) - length(replace(v_def, v_new, ''))) / length(v_new) <> 1 THEN
    RAISE EXCEPTION '20270239 is not applied';
  END IF;
  EXECUTE replace(v_def, v_new, v_old);
END
$undo$;
