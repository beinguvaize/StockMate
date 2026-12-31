-- 20270176_invoice_for_paid_named_bills
--
-- A bill for a named client gets its automatic invoice ('INV-' || sale id)
-- whether it is paid or not. Until now process_sale and edit_sale wrote it
-- only while money was still owed, so a client's cash / UPI / bank bill never
-- reached the Invoices page.
--
--   1. process_sale. The invoice is written when the bill names a client
--      that exists in this shop, paid or not. A credit bill (money owed) is
--      written exactly as before, client row or not. A bill paid in full is
--      written PAID with paid_amount = the bill total (v_status / v_paid,
--      the same figures the sales row gets). Walk-in bills (no client): no
--      invoice, as before.
--      delivery_status: a credit bill's invoice keeps 'PENDING' (the column
--      default it always had). A paid bill's is NULL, so it does not join
--      the phone's Dispatch list, which reads delivery_status = 'PENDING'
--      alone. A delivery bill gets its delivery fields from the web as now.
--
--   2. edit_sale. Same rule. Its soft DELETE of the old invoice left the row
--      in place, so INSERT ... ON CONFLICT (id) DO NOTHING kept the deleted
--      row and the edited bill lost its invoice (and its old total). The
--      insert now brings that row back with the edited client, date, total,
--      paid amount, status and items. Its number and delivery fields stay.
--
-- Nothing else changes. An invoice posts no ledger entry, no receipt and no
-- balance: gl_post_sales, _client_balance, get_pl_ranged and the cash book
-- read sales and client_payments, never invoices. GSTR-1 / GSTR-3B
-- (gst_outward_rows) skip the automatic 'INV-' || sale invoice. The invoice
-- number comes from tg_invoices_bill_number as for every automatic invoice
-- (the bill's own number when it has one, else the next INV-NNNN, in this
-- transaction, so a bill that fails takes no number).
--
-- New bills only. Bills saved before this keep no invoice (no backfill).
--
-- Both functions are patched as text from the live definition, and refuse to
-- run unless the live source is the one this was written against (prod, and
-- dev, which carry the same process_sale and edit_sale). Signatures do not
-- change, so no new overload; CREATE OR REPLACE keeps the grants.

-- ---------------------------------------------------------------------------
-- 1. process_sale
-- ---------------------------------------------------------------------------
DO $patch$
DECLARE
  v_sig text := 'public.process_sale(text,text,jsonb,numeric,text,text,text,uuid,uuid,text,uuid,text,text,numeric,numeric,timestamp with time zone,text,text,boolean)';
  v_def text;
  a text[][] := ARRAY[
    [E'  IF p_shop_id IS NOT NULL AND v_outstanding > 0 THEN\n    SELECT name INTO v_client_name FROM public.clients\n      WHERE id = p_shop_id AND tenant_id = v_tenant_id;\n    INSERT INTO public.invoices (\n      id, tenant_id, invoice_number, client_id, client_name, sale_id,\n      invoice_date, grand_total, paid_amount, payment_status, items, created_at\n    ) VALUES (',
     E'  -- invoice_for_paid_named_bills (20270176): every bill of a named client\n  -- gets its invoice, paid or not. Paid in full: PAID, paid_amount = total.\n  IF p_shop_id IS NOT NULL\n     AND (v_outstanding > 0\n          OR EXISTS (SELECT 1 FROM public.clients\n                      WHERE id = p_shop_id AND tenant_id = v_tenant_id)) THEN\n    SELECT name INTO v_client_name FROM public.clients\n      WHERE id = p_shop_id AND tenant_id = v_tenant_id;\n    INSERT INTO public.invoices (\n      id, tenant_id, invoice_number, client_id, client_name, sale_id,\n      invoice_date, grand_total, paid_amount, payment_status, items, created_at,\n      delivery_status\n    ) VALUES ('],
    [E'      p_items,\n      NOW()\n    )\n    ON CONFLICT (id) DO NOTHING;',
     E'      p_items,\n      NOW(),\n      -- A paid bill is not a delivery waiting to go out (20270176).\n      CASE WHEN v_outstanding > 0 THEN ''PENDING'' END\n    )\n    ON CONFLICT (id) DO NOTHING;']
  ];
  i int;
BEGIN
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_sig::regprocedure)
     <> 'eb2827e1c74e76aea92d70c994c51c0b' THEN
    RAISE EXCEPTION 'process_sale changed; re-anchor 20270176';
  END IF;
  SELECT pg_get_functiondef(v_sig::regprocedure) INTO v_def;
  FOR i IN 1 .. array_length(a, 1) LOOP
    IF (length(v_def) - length(replace(v_def, a[i][1], ''))) / length(a[i][1]) <> 1 THEN
      RAISE EXCEPTION 'process_sale anchor % not found exactly once', i;
    END IF;
    v_def := replace(v_def, a[i][1], a[i][2]);
  END LOOP;
  EXECUTE v_def;
END $patch$;

-- ---------------------------------------------------------------------------
-- 2. edit_sale
-- ---------------------------------------------------------------------------
DO $patch$
DECLARE
  v_sig text := 'public.edit_sale(text,jsonb,numeric,text,text,numeric,text,text,uuid,uuid,boolean)';
  v_def text;
  a text[][] := ARRAY[
    [E'  IF p_shop_id IS NOT NULL AND v_outstanding > 0 THEN\n    SELECT name INTO v_client_name FROM public.clients WHERE id = p_shop_id AND tenant_id = v_tenant_id;\n    INSERT INTO public.invoices (id, tenant_id, invoice_number, client_id, client_name, sale_id,\n      invoice_date, grand_total, paid_amount, payment_status, items, created_at)\n    VALUES (''INV-'' || p_id, v_tenant_id,\n      ''INV-'' || lpad((COALESCE((SELECT count(*)+1 FROM public.invoices WHERE tenant_id=v_tenant_id),1))::text, 4, ''0''),\n      p_shop_id, COALESCE(v_client_name, ''Walk-in''), p_id, v_eff_date, v_total_rounded, v_paid, v_status, p_items, NOW())\n    ON CONFLICT (id) DO NOTHING;',
     E'  -- invoice_for_paid_named_bills (20270176): every bill of a named client\n  -- keeps its invoice, paid or not. The soft DELETE above left the old row\n  -- in place; bring it back with the edited figures (its number and\n  -- delivery fields stay).\n  IF p_shop_id IS NOT NULL\n     AND (v_outstanding > 0\n          OR EXISTS (SELECT 1 FROM public.clients\n                      WHERE id = p_shop_id AND tenant_id = v_tenant_id)) THEN\n    SELECT name INTO v_client_name FROM public.clients WHERE id = p_shop_id AND tenant_id = v_tenant_id;\n    INSERT INTO public.invoices (id, tenant_id, invoice_number, client_id, client_name, sale_id,\n      invoice_date, grand_total, paid_amount, payment_status, items, created_at, delivery_status)\n    VALUES (''INV-'' || p_id, v_tenant_id,\n      ''INV-'' || lpad((COALESCE((SELECT count(*)+1 FROM public.invoices WHERE tenant_id=v_tenant_id),1))::text, 4, ''0''),\n      p_shop_id, COALESCE(v_client_name, ''Walk-in''), p_id, v_eff_date, v_total_rounded, v_paid, v_status, p_items, NOW(),\n      CASE WHEN v_outstanding > 0 THEN ''PENDING'' END)\n    ON CONFLICT (id) DO UPDATE\n      SET deleted_at     = NULL,\n          client_id      = EXCLUDED.client_id,\n          client_name    = EXCLUDED.client_name,\n          invoice_date   = EXCLUDED.invoice_date,\n          grand_total    = EXCLUDED.grand_total,\n          paid_amount    = EXCLUDED.paid_amount,\n          payment_status = EXCLUDED.payment_status,\n          items          = EXCLUDED.items\n      WHERE public.invoices.tenant_id = v_tenant_id;']
  ];
  i int;
BEGIN
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_sig::regprocedure)
     <> '21d4a65db62593431d421a91803e2284' THEN
    RAISE EXCEPTION 'edit_sale changed; re-anchor 20270176';
  END IF;
  SELECT pg_get_functiondef(v_sig::regprocedure) INTO v_def;
  FOR i IN 1 .. array_length(a, 1) LOOP
    IF (length(v_def) - length(replace(v_def, a[i][1], ''))) / length(a[i][1]) <> 1 THEN
      RAISE EXCEPTION 'edit_sale anchor % not found exactly once', i;
    END IF;
    v_def := replace(v_def, a[i][1], a[i][2]);
  END LOOP;
  EXECUTE v_def;
END $patch$;
