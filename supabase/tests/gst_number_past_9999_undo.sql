-- Undo of 20270287_gst_number_past_9999.sql: the body as it was, exactly. Before the undo of 20270284.
-- Not once a shop has passed 9999: its next GST invoice would be refused again. Run twice, the second run changes nothing.
SET LOCAL lock_timeout = '10s';

DO $patch$
DECLARE
  v_was  text := $s$LPAD(v_next_num::text, GREATEST(4, LENGTH(v_next_num::text)), '0')$s$;
  v_new  text := $s$LPAD(v_next_num::text, 4, '0')$s$;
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
  IF position(v_was IN v_src) = 0 THEN
    RAISE NOTICE 'convert_sale_to_invoice: already without it';
    RETURN;
  END IF;
  -- the md5 of the code without comments and without the line of 20270210: as 20270197 records it,
  -- with 20270248, and with 20270248 and 20270249
  v_code := md5(regexp_replace(regexp_replace(replace(v_src, v_was, v_new), E'\n *IF COALESCE\\(current_setting\\(''app\\.plan_lock_open''[^\n]*', '', 'g'), '--[^\n]*', '', 'g'));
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
  RAISE NOTICE 'convert_sale_to_invoice: as it was';
END
$patch$;

NOTIFY pgrst, 'reload schema';
