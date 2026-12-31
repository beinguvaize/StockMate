-- Edit bill in a shop without GST keeps the bill as it is: the request the web sends there
-- (each line's saved total, nothing about GST or round-off) on edit_purchase_bill. Ends in
-- RAISE EXCEPTION, so it always rolls back: 'RESULT n of m wrong'.
CREATE TEMP TABLE res (n serial, ok boolean) ON COMMIT PRESERVE ROWS;
CREATE TEMP TABLE shop (t uuid, u uuid) ON COMMIT PRESERVE ROWS;
INSERT INTO shop VALUES (gen_random_uuid(), gen_random_uuid());
CREATE OR REPLACE FUNCTION pg_temp.buy(p_id text, p_bill text, p_taxable numeric, p_with_gst boolean, p_round numeric DEFAULT NULL, p_pay text DEFAULT 'CREDIT') RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM public.process_purchase(p_id => p_id, p_product_id => 'EBG-P', p_quantity => 2, p_total_amount => p_taxable * 1.18 + COALESCE(p_round, 0), p_supplier_id => 'EBG-S-' || p_bill, p_payment_type => p_pay,
    p_date => '2026-12-20', p_notes => 'n', p_user_id => (SELECT u::text FROM shop), p_tenant_id => (SELECT t FROM shop), p_bill_no => p_bill,
    p_taxable_amount => p_taxable, p_tax_rate => 18, p_cgst_amount => p_taxable * 0.09, p_sgst_amount => p_taxable * 0.09, p_igst_amount => 0,
    p_itc_eligible => true, p_supplier_gstin => '32AAAAA0000A1Z5', p_place_of_supply => '32', p_round_off => p_round, p_prices_include_gst => p_with_gst);
  UPDATE public.purchases SET bill_id = p_bill WHERE id = p_id;
END $$;
-- everything a bill has: its lines, what is owed, stock and its cost, journal, cash
CREATE OR REPLACE FUNCTION pg_temp.has(p_bill text) RETURNS TABLE (what text, val text) LANGUAGE sql AS $$
  SELECT 'lines', string_agg((to_jsonb(p) - 'updated_at')::text, ' ' ORDER BY id) FROM public.purchases p WHERE bill_id = p_bill
  UNION ALL SELECT 'owed', balance::text FROM public.suppliers WHERE id = 'EBG-S-' || p_bill
  UNION ALL SELECT 'stock and its cost', string_agg(concat_ws(',', purchase_id, qty_remaining, unit_cost), ' ' ORDER BY purchase_id) FROM public.product_batches WHERE purchase_id LIKE p_bill || '-%'
  UNION ALL SELECT 'journal', string_agg(x, ' ' ORDER BY x) FROM (SELECT concat_ws(',', j.reference_id, a.code, sum(l.debit - l.credit)) AS x FROM public.gl_lines l JOIN public.gl_journals j ON j.id = l.journal_id JOIN public.gl_accounts a ON a.id = l.account_id
     WHERE l.deleted_at IS NULL AND j.deleted_at IS NULL AND j.reference_id::text LIKE p_bill || '-%' GROUP BY j.reference_id, a.code) q
  UNION ALL SELECT 'cash', string_agg(concat_ws(',', ref_id, direction, amount), ' ' ORDER BY ref_id, direction) FROM public.account_transactions WHERE ref_id LIKE p_bill || '-%' $$;

DO $t$
DECLARE t uuid := (SELECT s.t FROM shop s); u uuid := (SELECT s.u FROM shop s); r record; c record;
BEGIN
  INSERT INTO public.tenants (id, name, plan, status) VALUES (t, 'one', 'PRO', 'ACTIVE');
  INSERT INTO public.gl_accounts (tenant_id, code, name, type, category, normal_balance)
  SELECT t, c1, c1, y, y, b FROM (VALUES ('1000', 'ASSET', 'DEBIT'), ('1100', 'ASSET', 'DEBIT'), ('1200', 'ASSET', 'DEBIT'), ('1250', 'ASSET', 'DEBIT'), ('1300', 'ASSET', 'DEBIT'), ('2000', 'LIABILITY', 'CREDIT'),
    ('2200', 'LIABILITY', 'CREDIT'), ('4000', 'REVENUE', 'CREDIT'), ('5000', 'EXPENSE', 'DEBIT')) a(c1, y, b) WHERE NOT EXISTS (SELECT 1 FROM public.gl_accounts g WHERE g.tenant_id = t);
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (u::text, 'owner', t, ARRAY['OWNER']);
  INSERT INTO public.business_profile (id, tenant_id, tax_mode, gst_no, state) VALUES ('EBG-BP', t, 'EXCLUSIVE', '32CCCCC2222C1Z7', 'Kerala');
  INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance, is_default) VALUES ('EBG-CASH', t, 'Cash', 'CASH', 0, true);
  INSERT INTO public.inventory_locations (tenant_id, name, type) VALUES (t, 'W', 'WAREHOUSE');
  INSERT INTO public.products (id, tenant_id, name, "costPrice", "sellingPrice") VALUES ('EBG-P', t, 'p', 5, 10);
  INSERT INTO public.suppliers (id, tenant_id, name, gstin) SELECT 'EBG-S-EBG' || i, t, 's' || i, '32AAAAA0000A1Z5' FROM generate_series(1, 5) i;
  PERFORM set_config('request.jwt.claims', jsonb_build_object('sub', u, 'role', 'authenticated')::text, true), set_config('request.jwt.claim.sub', u::text, true);

  PERFORM pg_temp.buy('EBG1-a', 'EBG1', 100, false);
  PERFORM pg_temp.buy('EBG2-a', 'EBG2', 100, false), pg_temp.buy('EBG2-b', 'EBG2', 200, false, 0.40);
  PERFORM pg_temp.buy('EBG3-a', 'EBG3', 100, true), pg_temp.buy('EBG3-b', 'EBG3', 200, true, 0.40);
  PERFORM pg_temp.buy('EBG4-a', 'EBG4', 100, false, NULL, 'CASH');
  PERFORM pg_temp.buy('EBG5-a', 'EBG5', 100, true);

  FOR r IN SELECT * FROM (VALUES ('COMPOSITION'), ('UNREGISTERED')) ty(reg), (VALUES ('EBG1', 'before GST'), ('EBG2', 'before GST, a round-off'), ('EBG3', 'with GST, a round-off'), ('EBG4', 'before GST, cash'), ('EBG5', 'with GST')) b(bill, label) LOOP
    UPDATE public.business_profile SET gst_registration_type = r.reg WHERE id = 'EBG-BP';
    CREATE TEMP TABLE b4 AS SELECT * FROM pg_temp.has(r.bill);
    PERFORM public.edit_purchase_bill(t, r.bill, 'EBG-S-' || r.bill, min(payment_type), '2026-12-20', r.bill,
      jsonb_agg(jsonb_build_object('id', id, 'product_id', linked_product_id, 'quantity', quantity, 'total_amount', total_amount, 'unit_cost', total_amount / quantity, 'notes', notes) ORDER BY id), u::text)
      FROM public.purchases WHERE bill_id = r.bill;
    FOR c IN SELECT a.what, a.val, b.val AS was FROM pg_temp.has(r.bill) a JOIN b4 b USING (what) LOOP
      INSERT INTO res (ok) VALUES (c.val IS NOT DISTINCT FROM c.was);
      RAISE NOTICE '%  %, %: %', CASE WHEN c.val IS NOT DISTINCT FROM c.was THEN 'ok    ' ELSE 'WRONG ' END, r.reg, r.label, c.what || CASE WHEN c.val IS NOT DISTINCT FROM c.was THEN '' ELSE ' ' || COALESCE(c.val, 'none') || ', was ' || COALESCE(c.was, 'none') END;
    END LOOP;
    DROP TABLE b4;
  END LOOP;
  -- the bills did hold something to keep
  INSERT INTO res (ok) SELECT count(*) = 2 AND sum(round_off) = 0.80 FROM public.purchases WHERE tenant_id = t AND round_off <> 0;
  INSERT INTO res (ok) SELECT sum(balance) = 118 + 354.40 + 354.40 + 118 FROM public.suppliers WHERE tenant_id = t;
  INSERT INTO res (ok) SELECT count(*) = 1 FROM public.account_transactions WHERE ref_id = 'EBG4-a' AND amount = 118;
  RAISE EXCEPTION 'RESULT % of % wrong', (SELECT count(*) FROM res WHERE NOT ok), (SELECT count(*) FROM res);
END $t$;
