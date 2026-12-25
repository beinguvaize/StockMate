-- Undo of 20270293: the discount is capped at the goods rounded to paise again, with GST.
DO $undo$
DECLARE
  v_fn  regprocedure := to_regprocedure('public.till_bill_totals(jsonb,numeric,text)');
  v_src text;
  v_def text;
BEGIN
  SELECT prosrc INTO v_src FROM pg_proc WHERE oid = v_fn;
  IF md5(v_src) IS DISTINCT FROM '1a2665fc7ce37ce4378326c3f085c1f1' THEN
    RAISE EXCEPTION 'undo of 20270293: till_bill_totals is not the body 20270293 leaves; nothing changed';
  END IF;
  v_def := replace(pg_get_functiondef(v_fn), '0), v_sub);  -- 20270293: the exact goods', '0), ROUND(v_sub, 2));');
  v_def := replace(v_def, ' OR d = v_sub THEN 0  -- 20270293: nothing left to tax', ' THEN 0');
  EXECUTE v_def;
  SELECT prosrc INTO v_src FROM pg_proc WHERE oid = v_fn;
  IF md5(v_src) <> '928e5a8057951939a253b69a0c80a367' THEN
    RAISE EXCEPTION 'undo of 20270293: the old body did not come back; nothing changed';
  END IF;
END
$undo$;
