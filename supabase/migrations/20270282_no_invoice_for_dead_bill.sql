-- ============================================================================
-- No GST invoice for a voided or deleted bill
-- ============================================================================
--
-- GOES IN AFTER 20270279 (checked): it stands on the bill being held.
--
-- convert_sale_to_invoice did not look whether the bill still stands, so a GST invoice, with a number out
-- of the shop's series, could be made for a voided or deleted bill. Refused now, before a number is taken,
-- SQLSTATE 22023:
--   "This bill was voided, so a GST invoice cannot be made for it."    hint BILL_IS_VOIDED
--   "This bill was deleted, so a GST invoice cannot be made for it."   hint BILL_IS_DELETED
-- Also when the bill already has an invoice. A bill that was put back can be converted. A void or a delete
-- running at the same moment is waited for, and then seen.
--
-- NOT COVERED: the other way round. A bill that has its GST invoice can still be voided, and the invoice
-- stays as it is, as today. 20270283 is about that.
--
-- Not changed: everything else in the function; the rows there. One place, checked by the md5 of the code
-- without comments and without the line of 20270210. Same signature, owner, grants and settings (checked).
-- Run twice, the second run changes nothing.
--
-- Undo: supabase/tests/no_invoice_for_dead_bill_undo.sql (exact; before the undo of 20270279)
-- Test: supabase/tests/no_invoice_for_dead_bill_local.sh
-- ============================================================================

SET LOCAL lock_timeout = '10s';

DO $patch$
DECLARE
  v_mark text := 'no_invoice_for_dead_bill (20270282)';
  r      record;
  v_oid  oid;
  v_n    int;
  v_src  text;
  v_code text;
  v_meta text;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = 'convert_sale_to_invoice'
                  AND position('one_invoice_per_bill (20270279)' IN prosrc) > 0) THEN
    RAISE EXCEPTION 'apply 20270279 first; nothing changed';
  END IF;
  FOR r IN SELECT * FROM (VALUES
    ('convert_sale_to_invoice', '5f6115b4637598b4d61f3a24264ccc75 090174a441a52f047715afcdc9966a23 10b6dae02b7b5b31bfd68dc06abeaeff',
$was$  IF NOT FOUND THEN RAISE EXCEPTION 'Sale % not found for tenant %', p_sale_id, v_tenant_id; END IF;
$was$,
$new$  IF NOT FOUND THEN RAISE EXCEPTION 'Sale % not found for tenant %', p_sale_id, v_tenant_id; END IF;
  -- no_invoice_for_dead_bill (20270282): read with the bill held, so a void or a delete that was running
  -- has finished. No number is taken.
  IF v_sale.deleted_at IS NOT NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023', HINT = 'BILL_IS_DELETED',
      MESSAGE = 'This bill was deleted, so a GST invoice cannot be made for it.';
  END IF;
  IF v_sale.voided_at IS NOT NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023', HINT = 'BILL_IS_VOIDED',
      MESSAGE = 'This bill was voided, so a GST invoice cannot be made for it.';
  END IF;
$new$)) x(fn, bodies, was, new)
  LOOP
    SELECT count(*), min(oid::bigint)::oid INTO v_n, v_oid FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = r.fn;
    IF v_n <> 1 THEN
      RAISE EXCEPTION '% has % versions here, not one; nothing changed', r.fn, v_n;
    END IF;
    SELECT prosrc, concat_ws('|', proowner, proacl, provolatile, prosecdef, proconfig, pg_get_function_arguments(oid)) INTO v_src, v_meta FROM pg_proc WHERE oid = v_oid;
    IF position(v_mark IN v_src) > 0 THEN
      RAISE NOTICE '%: already has it', r.fn;
      CONTINUE;
    END IF;
    v_code := md5(regexp_replace(regexp_replace(v_src, E'\n *IF COALESCE\\(current_setting\\(''app\\.plan_lock_open''[^\n]*', '', 'g'), '--[^\n]*', '', 'g'));
    IF NOT v_code = ANY (string_to_array(r.bodies, ' ')) OR length(v_src) - length(replace(v_src, r.was, '')) <> length(r.was) THEN
      RAISE EXCEPTION '% is not the body this was written for (%); nothing changed', r.fn, v_code;
    END IF;
    EXECUTE replace(pg_get_functiondef(v_oid), r.was, r.new);
    IF (SELECT prosrc FROM pg_proc WHERE oid = v_oid) <> replace(v_src, r.was, r.new) THEN
      RAISE EXCEPTION '%: more than the one part changed', r.fn;
    END IF;
    IF (SELECT concat_ws('|', proowner, proacl, provolatile, prosecdef, proconfig, pg_get_function_arguments(oid)) FROM pg_proc WHERE oid = v_oid) IS DISTINCT FROM v_meta THEN
      RAISE EXCEPTION '%: owner, grants, settings or signature changed', r.fn;
    END IF;
    RAISE NOTICE '%: refuses', r.fn;
  END LOOP;
END
$patch$;

NOTIFY pgrst, 'reload schema';
