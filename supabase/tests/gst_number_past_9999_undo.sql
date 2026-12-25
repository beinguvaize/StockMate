-- Undo of 20270287_gst_number_past_9999.sql: both bodies as they were, exactly. Before the undo of 20270284.
-- Not once a shop has passed 9999: its next GST invoice would be refused, or get a number that is there already.
-- Run twice, the second run changes nothing.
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
    v_was := format('LPAD(%1$s::text, GREATEST(4, LENGTH(%1$s::text)), ''0'')', r.var);
    v_new := format('LPAD(%s::text, 4, ''0'')', r.var);
    SELECT count(*), min(oid::bigint)::oid INTO v_n, v_oid FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = r.fn;
    IF v_n <> 1 THEN
      RAISE EXCEPTION '% has % versions here, not one; nothing changed', r.fn, v_n;
    END IF;
    SELECT prosrc, concat_ws('|', proowner, proacl, provolatile, prosecdef, proconfig, pg_get_function_arguments(oid)) INTO v_src, v_meta FROM pg_proc WHERE oid = v_oid;
    IF position(v_was IN v_src) = 0 THEN
      RAISE NOTICE '%: already without it', r.fn;
      CONTINUE;
    END IF;
    v_code := md5(regexp_replace(regexp_replace(replace(v_src, v_was, v_new), E'\n *IF COALESCE\\(current_setting\\(''app\\.plan_lock_open''[^\n]*', '', 'g'), '--[^\n]*', '', 'g'));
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
    RAISE NOTICE '%: as it was', r.fn;
  END LOOP;
END
$patch$;

NOTIFY pgrst, 'reload schema';
