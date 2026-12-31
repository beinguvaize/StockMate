-- Undo of 20270249 (exact: the body comes back byte for byte). Invoices it
-- already retired stay deleted. Does nothing where 20270249 is not applied.
SET lock_timeout = '10s';

DO $u$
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
  v_old text; v_src text; i int;
BEGIN
  SELECT prosrc INTO v_old FROM pg_proc WHERE oid = v_sig;
  IF position('(20270249)' in v_old) = 0 THEN RAISE NOTICE 'undo 20270249: nothing to undo'; RETURN; END IF;
  v_src := v_old;
  FOR i IN 1 .. array_length(a, 1) LOOP
    IF (length(v_src) - length(replace(v_src, a[i][2], ''))) / length(a[i][2]) <> 1 THEN
      RAISE EXCEPTION 'undo 20270249: place % not found exactly once; not changed', i;
    END IF;
    v_src := replace(v_src, a[i][2], a[i][1]);
  END LOOP;
  IF md5(v_src) <> '249e77dcbdfc375c436b5b8cc1dea774' THEN
    RAISE EXCEPTION 'undo 20270249: the function was changed after 20270249 (md5 %); not restored', md5(v_src);
  END IF;
  EXECUTE replace(pg_get_functiondef(v_sig), v_old, v_src);
END $u$;
