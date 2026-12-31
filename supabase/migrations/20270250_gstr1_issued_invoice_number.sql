-- ==============================================================
-- 20270250: GSTR-1 shows the number on the issued invoice
-- ==============================================================
-- gst_outward_rows takes a bill's invoice number from the same lookup that
-- supplies a saved CGST / SGST / IGST split, so an invoice without a split
-- was skipped for its number too. "Make GST invoice"
-- (convert_sale_to_invoice) saves no split, and neither does the automatic
-- invoice, so GSTR-1 listed the bill's internal id instead of the number the
-- customer holds.
--
-- After, invoice_no of a bill is the first of these that exists:
--   1. the number of its live invoice that saved a split (as before)
--   2. the number of its live GST invoice (new)
--   3. the bill's own number (as before)
--   4. the number of its live automatic invoice, 'INV-' || bill (new)
--   5. the bill's id (as before)
-- Returns keep their id.
--
-- NUMBER ONLY. The invoice that decides the figures (fi, has_fi) is picked
-- exactly as before: no amount, rate, split, party or place of supply moves.
-- GSTR-3B does not read invoice_no. A past period read again shows the new
-- numbers; nothing stored is changed.
--
-- Patched in place from the live body (md5 1aa970ba7fda805835bf9b52cf9679c2).
-- Any other body stops this file. Running it twice changes nothing.
-- Undo: supabase/tests/gstr1_issued_invoice_number_undo.sql.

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
  IF position('(20270250)' in r.prosrc) > 0 THEN
    RAISE NOTICE '20270250: already applied';
    RETURN;
  END IF;
  IF md5(r.prosrc) <> '1aa970ba7fda805835bf9b52cf9679c2' THEN
    RAISE EXCEPTION '20270250: gst_outward_rows is not the version expected (md5 %); not changed', md5(r.prosrc);
  END IF;
  v_src := r.prosrc;
  FOR i IN 1 .. array_length(a, 1) LOOP
    IF (length(v_src) - length(replace(v_src, a[i][1], ''))) / length(a[i][1]) <> 1 THEN
      RAISE EXCEPTION '20270250: place % not found exactly once; not changed', i;
    END IF;
    v_src := replace(v_src, a[i][1], a[i][2]);
  END LOOP;
  v_def := pg_get_functiondef(v_sig);
  IF position(r.prosrc in v_def) = 0 THEN RAISE EXCEPTION '20270250: body not found in its definition; not changed'; END IF;
  EXECUTE replace(v_def, r.prosrc, v_src);
  SELECT p.prosrc, p.provolatile, p.prosecdef, p.proconfig, p.proacl::text AS acl, p.proowner INTO n FROM pg_proc p WHERE p.oid = v_sig;
  IF n.prosrc <> v_src OR (n.provolatile, n.prosecdef, n.proconfig, n.acl, n.proowner)
     IS DISTINCT FROM (r.provolatile, r.prosecdef, r.proconfig, r.acl, r.proowner) THEN
    RAISE EXCEPTION '20270250: body, settings or grants are not what was expected; not changed';
  END IF;
END $m$;
