-- ============================================================================
-- The GST invoice number keeps all its digits past 9999
-- ============================================================================
-- convert_sale_to_invoice writes the running number with LPAD(number, 4, '0'). LPAD also CUTS a
-- longer text: 10000 becomes "1000", an invoice that is there already, so the insert is refused, the
-- counter goes back with it, and every later try ends the same way. A shop would be stuck at its
-- 10,000th GST invoice of one series and year.
--
-- After: four digits up to 9999, as before; from 10000 on the whole number (as 20270120 and
-- 20270177 do for the other numbers). Nothing else in the function changes, no row changes.
--
-- Place: AFTER 20270249, 20270279, 20270282 and 20270284. Each of them changes this function and
-- stops at a body it does not know, so this one goes in last, and out first. 20270210 may go before
-- or after it. It stops when 20270284 is not in, and at any other body.
--
-- Run twice: the same result. Undo: supabase/tests/gst_number_past_9999_undo.sql
-- Test: supabase/tests/gst_number_past_9999_local.sh
-- ============================================================================

SET LOCAL lock_timeout = '10s';

DO $patch$
DECLARE
  v_was  text := $s$LPAD(v_next_num::text, 4, '0')$s$;
  v_new  text := $s$LPAD(v_next_num::text, GREATEST(4, LENGTH(v_next_num::text)), '0')$s$;
  v_oid  oid;
  v_n    int;
  v_src  text;
  v_code text;
  v_meta text;
BEGIN
  SELECT count(*), min(oid::bigint)::oid INTO v_n, v_oid FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = 'convert_sale_to_invoice';
  IF v_n <> 1 THEN
    RAISE EXCEPTION 'convert_sale_to_invoice has % versions here, not one; nothing changed', v_n;
  END IF;
  SELECT prosrc, concat_ws('|', proowner, proacl, provolatile, prosecdef, proconfig, pg_get_function_arguments(oid)) INTO v_src, v_meta FROM pg_proc WHERE oid = v_oid;
  IF position(v_new IN v_src) > 0 THEN
    RAISE NOTICE 'convert_sale_to_invoice: already has it';
    RETURN;
  END IF;
  IF position('new_customer_with_invoice (20270284)' IN v_src) = 0 THEN
    RAISE EXCEPTION 'apply 20270284 first; nothing changed';
  END IF;
  -- the md5 of the code without comments and without the line of 20270210: as 20270197 records it,
  -- with 20270248, and with 20270248 and 20270249
  v_code := md5(regexp_replace(regexp_replace(v_src, E'\n *IF COALESCE\\(current_setting\\(''app\\.plan_lock_open''[^\n]*', '', 'g'), '--[^\n]*', '', 'g'));
  IF NOT v_code = ANY (ARRAY['f43104fc617a5bb96f2626dc8fc17c87', '1c45f87735a111ad4216e33e2daeb1c3', '0189d820fd96ba273840c5db28272ff1']) OR length(v_src) - length(replace(v_src, v_was, '')) <> length(v_was) THEN
    RAISE EXCEPTION 'convert_sale_to_invoice is not the body this was written for (%); nothing changed', v_code;
  END IF;
  EXECUTE replace(pg_get_functiondef(v_oid), v_was, v_new);
  IF (SELECT prosrc FROM pg_proc WHERE oid = v_oid) <> replace(v_src, v_was, v_new) THEN
    RAISE EXCEPTION 'convert_sale_to_invoice: more than the one part changed';
  END IF;
  IF (SELECT concat_ws('|', proowner, proacl, provolatile, prosecdef, proconfig, pg_get_function_arguments(oid)) FROM pg_proc WHERE oid = v_oid) IS DISTINCT FROM v_meta THEN
    RAISE EXCEPTION 'convert_sale_to_invoice: owner, grants, settings or signature changed';
  END IF;
  RAISE NOTICE 'convert_sale_to_invoice: whole numbers past 9999';
END
$patch$;

NOTIFY pgrst, 'reload schema';
