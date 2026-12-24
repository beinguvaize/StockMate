-- ==============================================================
-- 20270249: a bill's GST invoice replaces its automatic invoice
-- ==============================================================
-- A named client's bill gets an automatic invoice, 'INV-' || bill
-- (process_sale; paid bills too since 20270176). "Make GST invoice"
-- (convert_sale_to_invoice, web and phone) added a second invoice and left
-- the first one live, so one bill was listed, and billed on the client's
-- statement, twice.
--
-- After, for a bill that has a live automatic invoice:
--   * the automatic one is soft-deleted in the same transaction. It is kept
--     with its number, which is never used again (as delete_sale does);
--   * its delivery details and its van stops move to the GST invoice, so a
--     delivery is not lost. A paid bill's empty delivery_status moves too:
--     its GST invoice no longer joins the phone's Dispatch list;
--   * if it has an e-invoice number (IRN), or one is on its way, the call is
--     refused and nothing is written: one bill must not get two IRNs. Same
--     states as delete_sale (BILL_HAS_IRN).
-- The GST invoice stays a row of its own: edit_sale, delete_sale and the
-- screens tell a GST invoice by its id not being 'INV-' || bill.
--
-- Header: taxable_amount and tax_total came from sales.subtotal and sales.tax,
-- which process_sale never fills, so the invoice said taxable = the whole
-- bill, tax 0. When the bill saved neither, they now come from
-- sale_gst_amount, the figure the ledger and the GST return use. The
-- CGST / SGST / IGST columns stay 0 on purpose: gst_outward_rows reads a
-- filled split instead of the bill's lines, and the return would lose the
-- rate. The printed invoice splits tax_total itself.
--
-- Books do not move: nothing posts from invoices. Existing pairs are not
-- repaired. Patched in place from the live body (production and DEV carry the
-- same, md5 249e77dcbdfc375c436b5b8cc1dea774): signature, settings, owner and
-- grants stay. Any other body stops this file. Running it twice changes
-- nothing. Undo: supabase/tests/gst_invoice_replaces_automatic_undo.sql.

SET lock_timeout = '10s';

DO $m$
DECLARE
  v_sig constant regprocedure := 'public.convert_sale_to_invoice(text,uuid,text,text,text,text,text,text,integer,text,text)'::regprocedure;
  a constant text[][] := ARRAY[
    [E'  v_due_date       date;\nBEGIN\n',
     E'  v_due_date       date;\n  v_auto           record;  -- gst_invoice_replaces_automatic (20270249)\nBEGIN\n'],
    [E'  v_fy       := public.current_indian_fy();\n',
     E'  -- The bill''s automatic invoice: this GST invoice takes its place (20270249).\n'
  || E'  SELECT * INTO v_auto FROM public.invoices\n'
  || E'   WHERE id = ''INV-'' || p_sale_id AND tenant_id = v_tenant_id AND deleted_at IS NULL FOR UPDATE;\n'
  || E'  IF v_auto.irn IS NOT NULL OR upper(COALESCE(v_auto.irn_status, '''')) IN (''SUCCESS'', ''PENDING'', ''PROCESSING'') THEN\n'
  || E'    RAISE EXCEPTION USING\n'
  || E'      MESSAGE = format(''Invoice %s of this bill has an e-invoice number (IRN), or one is being generated, so a second invoice cannot be made for the bill.'',\n'
  || E'                       COALESCE(v_auto.invoice_number, v_auto.id)),\n'
  || E'      HINT    = ''BILL_HAS_IRN'';\n'
  || E'  END IF;\n'
  || E'  v_fy       := public.current_indian_fy();\n'],
    [E'  v_tax          := COALESCE(v_sale.tax, 0);\n',
     E'  v_tax          := COALESCE(v_sale.tax, 0);\n'
  || E'  IF v_sale.tax IS NULL AND v_sale.subtotal IS NULL THEN  -- the bill saved neither: the books'' figure (20270249)\n'
  || E'    v_tax     := COALESCE(public.sale_gst_amount(v_sale.id, (SELECT g.tax_mode FROM public.gst_shop_settings(v_tenant_id) g), v_total), 0);\n'
  || E'    v_taxable := v_total - v_tax;\n'
  || E'  END IF;\n'],
    [E'  -- Promote sale: back-link + override walk-in customer details with the\n',
     E'  IF v_auto.id IS NOT NULL THEN  -- (20270249)\n'
  || E'    UPDATE public.invoices\n'
  || E'       SET delivery_required = v_auto.delivery_required, delivery_status = v_auto.delivery_status,\n'
  || E'           delivery_address = v_auto.delivery_address, delivery_zone = v_auto.delivery_zone,\n'
  || E'           delivery_date = v_auto.delivery_date, delivery_notes = v_auto.delivery_notes,\n'
  || E'           delivery_fee = v_auto.delivery_fee, delivery_proof = v_auto.delivery_proof,\n'
  || E'           failed_delivery_reason = v_auto.failed_delivery_reason,\n'
  || E'           vehicle_route_id = v_auto.vehicle_route_id, vehicle_no = v_auto.vehicle_no\n'
  || E'     WHERE id = v_invoice_id AND tenant_id = v_tenant_id;\n'
  || E'    UPDATE public.route_stops SET invoice_id = v_invoice_id WHERE invoice_id = v_auto.id AND tenant_id = v_tenant_id;\n'
  || E'    UPDATE public.invoices SET deleted_at = now() WHERE id = v_auto.id AND tenant_id = v_tenant_id;\n'
  || E'  END IF;\n\n'
  || E'  -- Promote sale: back-link + override walk-in customer details with the\n']
  ];
  r record; n record; v_src text; v_def text; i int;
BEGIN
  IF (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = 'convert_sale_to_invoice') <> 1 THEN
    RAISE EXCEPTION '20270249: convert_sale_to_invoice has more than one version; not changed';
  END IF;
  SELECT p.prosrc, p.provolatile, p.prosecdef, p.proconfig, p.proacl::text AS acl, p.proowner INTO r FROM pg_proc p WHERE p.oid = v_sig;
  IF position('(20270249)' in r.prosrc) > 0 THEN
    RAISE NOTICE '20270249: already applied';
    RETURN;
  END IF;
  IF md5(r.prosrc) <> '249e77dcbdfc375c436b5b8cc1dea774' THEN
    RAISE EXCEPTION '20270249: convert_sale_to_invoice is not the version expected (md5 %); not changed', md5(r.prosrc);
  END IF;
  v_src := r.prosrc;
  FOR i IN 1 .. array_length(a, 1) LOOP
    IF (length(v_src) - length(replace(v_src, a[i][1], ''))) / length(a[i][1]) <> 1 THEN
      RAISE EXCEPTION '20270249: place % not found exactly once; not changed', i;
    END IF;
    v_src := replace(v_src, a[i][1], a[i][2]);
  END LOOP;
  v_def := pg_get_functiondef(v_sig);
  IF position(r.prosrc in v_def) = 0 THEN RAISE EXCEPTION '20270249: body not found in its definition; not changed'; END IF;
  EXECUTE replace(v_def, r.prosrc, v_src);
  SELECT p.prosrc, p.provolatile, p.prosecdef, p.proconfig, p.proacl::text AS acl, p.proowner INTO n FROM pg_proc p WHERE p.oid = v_sig;
  IF n.prosrc <> v_src OR (n.provolatile, n.prosecdef, n.proconfig, n.acl, n.proowner)
     IS DISTINCT FROM (r.provolatile, r.prosecdef, r.proconfig, r.acl, r.proowner) THEN
    RAISE EXCEPTION '20270249: body, settings or grants are not what was expected; not changed';
  END IF;
END $m$;
