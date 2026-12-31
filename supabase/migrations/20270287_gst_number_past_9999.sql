-- ============================================================================
-- The GST invoice number keeps all its digits past 9999
-- ============================================================================
-- Two functions write the running number of a GST invoice, both from the same counter, both with
-- LPAD(number, 4, '0'): convert_sale_to_invoice ("Make GST invoice") and issue_invoice_number (the web,
-- for a bill whose invoice the server did not make). LPAD also CUTS a longer text: 10000 becomes "1000".
--   convert_sale_to_invoice: that invoice is there already, so the insert is refused, the counter goes
--   back with it, and every later try ends the same way.
--   issue_invoice_number: nothing refuses, so one number would be given to several invoices.
--
-- After: four digits up to 9999, as before; from 10000 on the whole number (as 20270120 and
-- 20270177 do for the other numbers). Nothing else in the functions changes, no row changes.
--
-- Place: AFTER 20270249, 20270279, 20270282 and 20270284. Each of them changes convert_sale_to_invoice
-- and stops at a body it does not know, so this one goes in last, and out first. 20270210 may go before
-- or after it. It stops when 20270284 is not in, and at any other body of either function; then neither
-- is changed.
--
-- Run twice: the same result. Undo: supabase/tests/gst_number_past_9999_undo.sql
-- Test: supabase/tests/gst_number_past_9999_local.sh
-- ============================================================================

SET LOCAL lock_timeout = '10s';

DO $patch$
DECLARE
  r      record;
  v_was  text;
  v_new  text;
  v_oid  oid;
  v_n    int;
  v_src  text;
  v_code text;
  v_meta text;
BEGIN
  -- the md5s: the code without comments and without the line of 20270210. convert_sale_to_invoice as 20270197
  -- records it, with 20270248, and with 20270248 and 20270249; issue_invoice_number as 20270141 leaves it
  FOR r IN SELECT * FROM (VALUES
    ('convert_sale_to_invoice', 'v_next_num', 'new_customer_with_invoice (20270284)', ARRAY['f43104fc617a5bb96f2626dc8fc17c87', '1c45f87735a111ad4216e33e2daeb1c3', '0189d820fd96ba273840c5db28272ff1']),
    ('issue_invoice_number', 'v_seq', NULL, ARRAY['0ee2b2ec6ef699009848308c0e6ebd6f'])
  ) AS x(fn, var, needs, codes) LOOP
    v_was := format('LPAD(%s::text, 4, ''0'')', r.var);
    v_new := format('LPAD(%1$s::text, GREATEST(4, LENGTH(%1$s::text)), ''0'')', r.var);
    SELECT count(*), min(oid::bigint)::oid INTO v_n, v_oid FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = r.fn;
    IF v_n <> 1 THEN
      RAISE EXCEPTION '% has % versions here, not one; nothing changed', r.fn, v_n;
    END IF;
    SELECT prosrc, concat_ws('|', proowner, proacl, provolatile, prosecdef, proconfig, pg_get_function_arguments(oid)) INTO v_src, v_meta FROM pg_proc WHERE oid = v_oid;
    IF position(v_new IN v_src) > 0 THEN
      RAISE NOTICE '%: already has it', r.fn;
      CONTINUE;
    END IF;
    IF r.needs IS NOT NULL AND position(r.needs IN v_src) = 0 THEN
      RAISE EXCEPTION 'apply 20270284 first; nothing changed';
    END IF;
    v_code := md5(regexp_replace(regexp_replace(v_src, E'\n *IF COALESCE\\(current_setting\\(''app\\.plan_lock_open''[^\n]*', '', 'g'), '--[^\n]*', '', 'g'));
    IF NOT v_code = ANY (r.codes) OR length(v_src) - length(replace(v_src, v_was, '')) <> length(v_was) THEN
      RAISE EXCEPTION '% is not the body this was written for (%); nothing changed', r.fn, v_code;
    END IF;
    EXECUTE replace(pg_get_functiondef(v_oid), v_was, v_new);
    IF (SELECT prosrc FROM pg_proc WHERE oid = v_oid) <> replace(v_src, v_was, v_new) THEN
      RAISE EXCEPTION '%: more than the one part changed', r.fn;
    END IF;
    IF (SELECT concat_ws('|', proowner, proacl, provolatile, prosecdef, proconfig, pg_get_function_arguments(oid)) FROM pg_proc WHERE oid = v_oid) IS DISTINCT FROM v_meta THEN
      RAISE EXCEPTION '%: owner, grants, settings or signature changed', r.fn;
    END IF;
    RAISE NOTICE '%: whole numbers past 9999', r.fn;
  END LOOP;
END
$patch$;

NOTIFY pgrst, 'reload schema';
