-- Undo of 20270250: gst_outward_rows back to its exact earlier body.

SET lock_timeout = '10s';

DO $m$
DECLARE
  v_sig constant regprocedure := 'public.gst_outward_rows(uuid,date,date)'::regprocedure;
  a constant text[][] := ARRAY[
    [E'           COALESCE(NULLIF(btrim(fi.invoice_number), ''''), NULLIF(btrim(d.bill_no), ''''), d.id) AS invoice_no,\n',
     E'           COALESCE(NULLIF(btrim(fi.invoice_number), ''''), num.gst_no, NULLIF(btrim(d.bill_no), ''''), num.auto_no, d.id) AS invoice_no,\n'],
    [E'         LIMIT 1) fi ON true\n  ), lines AS (\n',
     E'         LIMIT 1) fi ON true\n'
  || E'      -- The issued number only (20270250); fi alone decides the figures.\n'
  || E'      LEFT JOIN LATERAL (\n'
  || E'        SELECT (array_agg(btrim(i.invoice_number) ORDER BY i.created_at DESC NULLS LAST, i.id)\n'
  || E'                  FILTER (WHERE i.id <> ''INV-'' || d.id))[1] AS gst_no,\n'
  || E'               max(btrim(i.invoice_number)) FILTER (WHERE i.id = ''INV-'' || d.id) AS auto_no\n'
  || E'          FROM public.invoices i\n'
  || E'         WHERE d.kind = ''SALE'' AND i.tenant_id = p_tenant_id AND i.sale_id = d.id\n'
  || E'           AND i.deleted_at IS NULL AND btrim(i.invoice_number) <> '''') num ON true\n'
  || E'  ), lines AS (\n']
  ];
  r record; n record; v_src text; v_def text; i int;
BEGIN
  SELECT p.prosrc, p.provolatile, p.prosecdef, p.proconfig, p.proacl::text AS acl, p.proowner INTO r FROM pg_proc p WHERE p.oid = v_sig;
  IF position('(20270250)' in r.prosrc) = 0 THEN
    RAISE NOTICE '20270250 undo: not applied, nothing to undo';
    RETURN;
  END IF;
  v_src := r.prosrc;
  FOR i IN 1 .. array_length(a, 1) LOOP
    IF (length(v_src) - length(replace(v_src, a[i][2], ''))) / length(a[i][2]) <> 1 THEN
      RAISE EXCEPTION '20270250 undo: place % not found exactly once; not changed', i;
    END IF;
    v_src := replace(v_src, a[i][2], a[i][1]);
  END LOOP;
  IF md5(v_src) <> '1aa970ba7fda805835bf9b52cf9679c2' THEN RAISE EXCEPTION '20270250 undo: result is not the old body; not changed'; END IF;
  v_def := pg_get_functiondef(v_sig);
  IF position(r.prosrc in v_def) = 0 THEN RAISE EXCEPTION '20270250 undo: body not found in its definition; not changed'; END IF;
  EXECUTE replace(v_def, r.prosrc, v_src);
  SELECT p.prosrc, p.provolatile, p.prosecdef, p.proconfig, p.proacl::text AS acl, p.proowner INTO n FROM pg_proc p WHERE p.oid = v_sig;
  IF n.prosrc <> v_src OR (n.provolatile, n.prosecdef, n.proconfig, n.acl, n.proowner)
     IS DISTINCT FROM (r.provolatile, r.prosecdef, r.proconfig, r.acl, r.proowner) THEN
    RAISE EXCEPTION '20270250 undo: body, settings or grants are not what was expected; not changed';
  END IF;
END $m$;
