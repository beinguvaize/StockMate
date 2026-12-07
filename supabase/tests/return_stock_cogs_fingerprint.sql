-- ==============================================================
-- Sales return: stock and COGS fingerprint (20270102)
-- ==============================================================
-- 20270102_return_credit_in_client_balance.sql may only change the CLIENT
-- BALANCE side of a sales return. This script runs one fixed scenario with
-- real items and batches (credit sale, part return, reversal, second return)
-- and prints a fingerprint of everything on the stock / COGS / GL side:
-- batches, balances, batch consumption, movement log, products.stock and
-- costPrice, sales.totalCogs, the return's batch_restores / cost_reversed /
-- lines, and the SALE and SALE_RETURN journal lines. Ids, the run tag and
-- timestamps are stripped, so the text is the same on every run.
--
-- Run it before the migration and after: the two fingerprints must be equal.
-- Ends in RAISE EXCEPTION 'FINGERPRINT <md5> ...' either way, so nothing
-- persists. Builds its own throwaway shop. Run on DEV.

DO $t$
DECLARE
  tag text := substr(md5(gen_random_uuid()::text), 1, 6);
  t uuid := gen_random_uuid(); u uuid := gen_random_uuid(); w uuid := gen_random_uuid();
  k text; c text; fp text := ''; part text;
BEGIN
  k := 'PRF' || tag || '-'; c := k || 'C';
  INSERT INTO public.tenants (id, name, slug) VALUES (t, 'Return fingerprint ' || tag, 'rf-test-' || tag);
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (u::text, 'rf owner', t, ARRAY['OWNER']);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', u, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', u::text, true);
  INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance, is_default) VALUES (k || 'CASH', t, 'Cash', 'CASH', 0, true);
  INSERT INTO public.inventory_locations (id, tenant_id, name, type) VALUES (w, t, 'W', 'WAREHOUSE');
  INSERT INTO public.clients (id, tenant_id, name) VALUES (c, t, 'rf client');
  INSERT INTO public.products (id, tenant_id, name, "costPrice", "sellingPrice", "taxRate", tax_rate)
  VALUES (k || 'P1', t, 'rf one', 10, 30, 0, 0), (k || 'P2', t, 'rf two', 20, 50, 0, 0);
  INSERT INTO public.product_batches (tenant_id, product_id, received_date, unit_cost, qty_received, qty_remaining) VALUES
    (t, k || 'P1', DATE '2026-10-01', 8, 5, 5), (t, k || 'P1', DATE '2026-10-05', 12, 5, 5), (t, k || 'P2', DATE '2026-10-02', 20, 4, 4);
  INSERT INTO public.inventory_balances (location_id, product_id, quantity, tenant_id) VALUES (w, k || 'P1', 10, t), (w, k || 'P2', 4, t);

  PERFORM public.process_sale(p_id => k || 'S1', p_shop_id => c,
    p_items => jsonb_build_array(jsonb_build_object('id', k || 'P1', 'quantity', 7, 'name', 'rf one', 'rate', 30, 'taxRate', 0),
                                 jsonb_build_object('id', k || 'P2', 'quantity', 2, 'name', 'rf two', 'rate', 50, 'taxRate', 0)),
    p_total_amount => 310, p_payment_method => 'CREDIT', p_payment_status => 'UNPAID', p_date => '2026-11-01',
    p_user_id => u, p_location_id => w, p_tenant_id => t, p_paid_amount => 100);

  FOR part IN SELECT unnest(ARRAY['return', 'reverse', 'second']) LOOP
    IF part = 'return' THEN
      PERFORM public.process_sales_return(k || 'R1', t, k || 'S1', NULL, c, 'rf client',
        jsonb_build_array(jsonb_build_object('id', k || 'P1', 'name', 'rf one', 'quantity', 3, 'rate', 30)), 90, 'rf', DATE '2026-11-03');
    ELSIF part = 'reverse' THEN
      PERFORM public.reverse_sales_return(k || 'R1', t);
    ELSE
      PERFORM public.process_sales_return(k || 'R2', t, k || 'S1', NULL, c, 'rf client',
        jsonb_build_array(jsonb_build_object('id', k || 'P2', 'name', 'rf two', 'quantity', 1, 'rate', 50)), 50, 'rf', DATE '2026-11-04');
    END IF;

    fp := fp || E'\n[' || part || '] batches ' || COALESCE((SELECT string_agg(replace(product_id, k, '') || ':' || unit_cost || ':' || qty_remaining, ' ' ORDER BY product_id, received_date)
                     FROM public.product_batches WHERE tenant_id = t), '')
       || ' | balances ' || COALESCE((SELECT string_agg(replace(product_id, k, '') || ':' || quantity, ' ' ORDER BY product_id) FROM public.inventory_balances WHERE tenant_id = t), '')
       || ' | products ' || COALESCE((SELECT string_agg(replace(id, k, '') || ':' || stock || ':' || "costPrice", ' ' ORDER BY id) FROM public.products WHERE tenant_id = t), '')
       || ' | consumption ' || COALESCE((SELECT string_agg(replace(product_id, k, '') || ':' || unit_cost || ':' || qty_taken, ' ' ORDER BY product_id, unit_cost, qty_taken)
                     FROM public.sale_batch_consumption WHERE tenant_id = t), '')
       || ' | moves ' || COALESCE((SELECT string_agg(COALESCE(product_name, '') || ':' || type || ':' || quantity || ':' || replace(reason, k, ''), ' ' ORDER BY product_name, type, quantity, reason)
                     FROM public.movement_log WHERE tenant_id = t), '')
       || ' | sale cogs ' || COALESCE((SELECT "totalCogs"::text FROM public.sales WHERE id = k || 'S1'), '-')
       || ' | returns ' || COALESCE((SELECT string_agg(replace(r.id, k, '') || ':' || r.total_amount || ':' || COALESCE(r.cost_reversed::text, '-') || ':'
                        || COALESCE((SELECT string_agg(replace(x->>'product_id', k, '') || '/' || (x->>'qty') || '/' || (x->>'unit_cost'), ',' ORDER BY x->>'product_id', x->>'unit_cost')
                                       FROM jsonb_array_elements(COALESCE(r.batch_restores, '[]'::jsonb)) x), ''), ' ' ORDER BY r.id)
                     FROM public.sales_returns r WHERE r.tenant_id = t), '')
       || ' | return lines ' || COALESCE((SELECT string_agg(replace(product_id, k, '') || ':' || quantity || ':' || COALESCE(cost_price::text, '-'), ' ' ORDER BY product_id, quantity)
                     FROM public.sales_return_items WHERE tenant_id = t AND deleted_at IS NULL), '')
       || ' | gl ' || COALESCE((SELECT string_agg(g.reference_type || ':' || replace(g.reference_id, k, '') || ':' || ga.code || ':' || COALESCE(l.debit, 0) || ':' || COALESCE(l.credit, 0), ' '
                                 ORDER BY g.reference_type, g.reference_id, ga.code, l.debit, l.credit)
                     FROM public.gl_journals g JOIN public.gl_lines l ON l.journal_id = g.id JOIN public.gl_accounts ga ON ga.id = l.account_id
                    WHERE g.tenant_id = t AND g.reference_type IN ('SALE', 'SALE_RETURN')), '');
  END LOOP;

  RAISE EXCEPTION 'FINGERPRINT % %', md5(fp), fp;
END
$t$;
