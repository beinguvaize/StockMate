-- ==============================================================
-- 20270256  GST returns: a voided bill takes its sales returns with it
-- ==============================================================
-- Before: gst_outward_rows (behind GSTR-3B 3.1 and GSTR-1) leaves a voided
-- bill out but still counts a sales return made on it before the void. For a
-- bill of 1,000 + GST 180 with half returned and then voided, 3.1 showed
-- minus 500 and minus GST 90 for a bill that is not there. The profit report
-- and the GL were put right by 20270167; this is the same rule, by the same
-- function (sale_void_for_books), for the GST figures.
--
-- After: a return whose bill is voided is not counted: not in 3.1, not in
-- its return counts, not in GSTR-1's returns figure. An un-void brings both
-- back. A return with no bill behind it, and every return of a live bill,
-- count as before.
--
-- Read-only function, same signature, same grants; nothing stored changes.
-- get_pl_ranged and the GL are not touched.
--
-- Order: apply 20270250 (PR 487) FIRST. It accepts only today's text of this
-- function, so it would refuse to run after this one. This one runs after it
-- or without it.
-- Atomic: one DO statement. A second apply is refused.
-- Undo: supabase/tests/gst_void_drops_its_returns_undo.sql

DO $mig$
DECLARE
  v_sig constant regprocedure := 'public.gst_outward_rows(uuid,date,date)'::regprocedure;
  v_old constant text := E'       AND r.deleted_at IS NULL\n       AND r.date BETWEEN p_from AND p_to\n';
  v_new constant text := E'       AND r.deleted_at IS NULL\n'
    || E'       -- gst_void_drops_its_returns (20270256): a voided bill''s returns go with it.\n'
    || E'       AND (r.sale_id IS NULL OR NOT public.sale_void_for_books(r.tenant_id, r.sale_id))\n'
    || E'       AND r.date BETWEEN p_from AND p_to\n';
  r record;
  n record;
  v_def text;
BEGIN
  PERFORM set_config('lock_timeout', '10s', true);

  SELECT p.prosrc, p.provolatile, p.prosecdef, p.proconfig, p.proacl::text AS acl, p.proowner
    INTO r FROM pg_proc p WHERE p.oid = v_sig;
  IF position('(20270256)' IN r.prosrc) > 0 THEN
    RAISE EXCEPTION '20270256: already applied';
  END IF;
  IF to_regprocedure('public.sale_void_for_books(uuid,text)') IS NULL THEN
    RAISE EXCEPTION '20270256: needs 20270167 (sale_void_for_books)';
  END IF;
  IF (length(r.prosrc) - length(replace(r.prosrc, v_old, ''))) / length(v_old) <> 1 THEN
    RAISE EXCEPTION '20270256: the returns filter was not found exactly once in gst_outward_rows; nothing changed';
  END IF;

  v_def := pg_get_functiondef(v_sig);
  EXECUTE replace(v_def, v_old, v_new);

  SELECT p.prosrc, p.provolatile, p.prosecdef, p.proconfig, p.proacl::text AS acl, p.proowner
    INTO n FROM pg_proc p WHERE p.oid = v_sig;
  IF n.prosrc <> replace(r.prosrc, v_old, v_new)
     OR (n.provolatile, n.prosecdef, n.proconfig, n.acl, n.proowner)
        IS DISTINCT FROM (r.provolatile, r.prosecdef, r.proconfig, r.acl, r.proowner) THEN
    RAISE EXCEPTION '20270256 self-check: body, settings or grants are not what was expected';
  END IF;
END
$mig$;
