-- ==============================================================
-- 20270239 restore_keeps_counters_exact
-- ==============================================================
-- A shop restore keeps the HIGHER of the saved and the current invoice
-- counter, so a number already given to a customer is never issued again.
-- That merge updated every counter row, also when the saved number already
-- was the higher (or equal) one. The table's updated_at trigger then stamped
-- the row with the restore's time, so a restored shop was not the shop that
-- was saved: same numbers, a different time. (The updated_at triggers are not
-- guarded for a restore because a restore only deletes and inserts; this
-- merge is its one UPDATE.)
--
-- Now a counter is touched only when the current number is higher. Which
-- number comes next does not change in any case.
--
-- One anchor in _restore_from; signature, owner and grants stay as they are.
-- Undo: supabase/tests/restore_keeps_counters_exact_undo.sql

DO $mig$
DECLARE
  v_sig regprocedure := 'public._restore_from(uuid,uuid,text)'::regprocedure;
  v_def text := pg_get_functiondef(v_sig);
  v_old text := E'  DO UPDATE SET last_number = GREATEST(ic.last_number, EXCLUDED.last_number);\n';
  v_new text := E'  DO UPDATE SET last_number = EXCLUDED.last_number\n'
             || E'   -- 20270239: only a counter that moved on after the backup is touched\n'
             || E'   WHERE EXCLUDED.last_number > ic.last_number;\n';
BEGIN
  PERFORM set_config('lock_timeout', '10s', true);
  IF position('20270239' in v_def) > 0 THEN
    RAISE EXCEPTION '20270239: already applied';
  END IF;
  IF (length(v_def) - length(replace(v_def, v_old, ''))) / length(v_old) <> 1 THEN
    RAISE EXCEPTION '20270239: _restore_from is not a body this was written against';
  END IF;
  EXECUTE replace(v_def, v_old, v_new);
END
$mig$;
