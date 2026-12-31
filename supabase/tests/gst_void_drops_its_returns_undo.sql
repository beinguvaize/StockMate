-- UNDO 20270256 (exact: the two added lines come out of gst_outward_rows)
DO $undo$
DECLARE
  v_add constant text := E'       -- gst_void_drops_its_returns (20270256): a voided bill''s returns go with it.\n'
    || E'       AND (r.sale_id IS NULL OR NOT public.sale_void_for_books(r.tenant_id, r.sale_id))\n';
  v_def text := pg_get_functiondef('public.gst_outward_rows(uuid,date,date)'::regprocedure);
BEGIN
  PERFORM set_config('lock_timeout', '10s', true);
  IF (length(v_def) - length(replace(v_def, v_add, ''))) / length(v_add) <> 1 THEN
    RAISE EXCEPTION '20270256 undo: the lines are not there exactly once; nothing changed';
  END IF;
  EXECUTE replace(v_def, v_add, '');
END $undo$;
