-- ==============================================================
-- Counter (FULFILLED) bill: stock, batch, cost and GL fingerprint (20270192/93)
-- ==============================================================
-- 20270192 (dispatch_sale, edit_sale, void_sale, unvoid_sale) and 20270193
-- (process_sales_return) may change only DELIVERY bills. This script runs one
-- fixed counter-bill scenario through every function they patch and through
-- process_sale (not patched): two batches with different expiries, a product
-- with no batch (costPrice fallback), a partly covered line, a second
-- location, a credit bill, a part return, an edit, a void and an unvoid,
-- a return undo. It prints a fingerprint of: sales (totalCogs, status,
-- fulfillment, location), sale_batch_consumption, product_batches,
-- inventory_balances, movement_log (type, qty, reason, date), products
-- (stock, costPrice), the return (batch_restores, cost_reversed, line cost)
-- and every GL journal line. Ids, the run tag and timestamps are stripped,
-- so the text is the same on every run on the same day.
--
-- Run it before the migrations and after: the fingerprints must be equal.
--
-- 20270194 (a return restocks the bill's warehouse) changes ONE line on
-- purpose: R1 returns 3 x P1 of S1, a bill at W2. Before, they went to W1
-- (the oldest warehouse); now to W2. So BAL reads W1|P1|9 ... W2|P1|6 instead
-- of W1|P1|12 ... W2|P1|3; every other line (sales, cost, batches, movement
-- log, products, the return, GL) is equal. 20270195/96/97 change nothing here.
-- Ends in RAISE EXCEPTION 'FINGERPRINT <md5> ...' either way, so nothing
-- persists. Builds its own throwaway shop. Run on DEV.

DO $t$
DECLARE
  tag text := substr(md5(gen_random_uuid()::text), 1, 6);
  t uuid := gen_random_uuid(); u uuid := gen_random_uuid();
  w1 uuid := gen_random_uuid(); w2 uuid := gen_random_uuid();
  k text; c text; fp text := ''; part text;
BEGIN
  k := 'FFP' || tag || '-'; c := k || 'C';
  INSERT INTO public.tenants (id, name, slug) VALUES (t, 'Fulfilled fingerprint ' || tag, 'ffp-test-' || tag);
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (u::text, 'ffp owner', t, ARRAY['OWNER']);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', u, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', u::text, true);
  INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance, is_default) VALUES (k || 'CASH', t, 'Cash', 'CASH', 0, true);
  INSERT INTO public.inventory_locations (id, tenant_id, name, type, created_at) VALUES
    (w1, t, 'W1', 'WAREHOUSE', now() - interval '2 days'), (w2, t, 'W2', 'WAREHOUSE', now() - interval '1 day');
  INSERT INTO public.clients (id, tenant_id, name) VALUES (c, t, 'ffp client');
  INSERT INTO public.products (id, tenant_id, name, "costPrice", "sellingPrice", "taxRate", tax_rate) VALUES
    (k || 'P1', t, 'ffp one', 10, 30, 0, 0), (k || 'P2', t, 'ffp two', 20, 50, 0, 0), (k || 'P3', t, 'ffp three', 15, 40, 0, 0);
  -- P1: the later-received batch expires first, so expiry order wins.
  INSERT INTO public.product_batches (tenant_id, product_id, received_date, expiry_date, unit_cost, qty_received, qty_remaining) VALUES
    (t, k || 'P1', DATE '2026-10-01', DATE '2027-06-01', 8, 5, 5),
    (t, k || 'P1', DATE '2026-10-05', DATE '2027-01-01', 12, 5, 5),
    (t, k || 'P2', DATE '2026-10-02', NULL, 20, 2, 2);
  INSERT INTO public.inventory_balances (location_id, product_id, quantity, tenant_id) VALUES
    (w1, k || 'P1', 10, t), (w1, k || 'P2', 4, t), (w1, k || 'P3', 6, t),
    (w2, k || 'P1', 10, t), (w2, k || 'P2', 4, t), (w2, k || 'P3', 6, t);

  -- S1: counter, credit, at W2; P2 3 of which 2 batched + 1 at costPrice; P3 no batch.
  PERFORM public.process_sale(p_id => k || 'S1', p_shop_id => c,
    p_items => jsonb_build_array(jsonb_build_object('id', k || 'P1', 'quantity', 7, 'name', 'ffp one', 'rate', 30, 'taxRate', 0),
                                 jsonb_build_object('id', k || 'P2', 'quantity', 3, 'name', 'ffp two', 'rate', 50, 'taxRate', 0),
                                 jsonb_build_object('id', k || 'P3', 'quantity', 2, 'name', 'ffp three', 'rate', 40, 'taxRate', 0)),
    p_total_amount => 440, p_payment_method => 'CREDIT', p_payment_status => 'UNPAID', p_date => '2026-11-01',
    p_user_id => u, p_tenant_id => t, p_location_id => w2, p_paid_amount => 0);
  -- S2: counter, cash, no location (oldest warehouse).
  PERFORM public.process_sale(p_id => k || 'S2', p_items => jsonb_build_array(
      jsonb_build_object('id', k || 'P1', 'quantity', 2, 'name', 'ffp one', 'rate', 30, 'taxRate', 0)),
    p_total_amount => 60, p_payment_method => 'CASH', p_date => '2026-11-02', p_user_id => u, p_tenant_id => t);
  -- part return of S1, then an edit of S2, a void and unvoid of S2
  PERFORM public.process_sales_return(p_id => k || 'R1', p_tenant_id => t, p_sale_id => k || 'S1', p_invoice_id => NULL,
    p_client_id => c, p_client_name => 'ffp client',
    p_items => jsonb_build_array(jsonb_build_object('id', k || 'P1', 'quantity', 3, 'name', 'ffp one', 'rate', 30, 'taxRate', 0)),
    p_total_amount => 90, p_reason => 'ffp', p_date => DATE '2026-11-03');
  PERFORM public.edit_sale(p_id => k || 'S2', p_items => jsonb_build_array(
      jsonb_build_object('id', k || 'P1', 'quantity', 1, 'name', 'ffp one', 'rate', 30, 'taxRate', 0),
      jsonb_build_object('id', k || 'P3', 'quantity', 1, 'name', 'ffp three', 'rate', 40, 'taxRate', 0)),
    p_total_amount => 70, p_payment_method => 'CASH', p_payment_status => 'PAID', p_date => '2026-11-02', p_user_id => u, p_tenant_id => t);
  PERFORM public.void_sale(k || 'S2', 'ffp', u);
  PERFORM public.unvoid_sale(k || 'S2', 70, u);
  -- a second return of S1 and its undo
  PERFORM public.process_sales_return(p_id => k || 'R2', p_tenant_id => t, p_sale_id => k || 'S1', p_invoice_id => NULL,
    p_client_id => c, p_client_name => 'ffp client',
    p_items => jsonb_build_array(jsonb_build_object('id', k || 'P2', 'quantity', 1, 'name', 'ffp two', 'rate', 50, 'taxRate', 0)),
    p_total_amount => 50, p_reason => 'ffp', p_date => DATE '2026-11-04');
  PERFORM public.reverse_sales_return(k || 'R2', t);

  SELECT string_agg(format('%s|%s|%s|%s|%s|%s|%s', replace(id, k, ''), "totalCogs", "totalAmount", "paymentStatus",
                           fulfillment_status, CASE location_id WHEN w1 THEN 'W1' WHEN w2 THEN 'W2' END, voided_at IS NULL), ';' ORDER BY id)
    INTO part FROM public.sales WHERE tenant_id = t;
  fp := fp || 'SALES ' || part || E'\n';
  SELECT string_agg(format('%s|%s|%s|%s|%s', replace(c2.sale_id, k, ''), replace(c2.product_id, k, ''), b.received_date, c2.qty_taken, c2.unit_cost), ';'
                    ORDER BY c2.sale_id, c2.product_id, b.received_date, c2.qty_taken)
    INTO part FROM public.sale_batch_consumption c2 JOIN public.product_batches b ON b.id = c2.batch_id WHERE c2.tenant_id = t;
  fp := fp || 'CONS ' || COALESCE(part, '') || E'\n';
  SELECT string_agg(format('%s|%s|%s|%s|%s|%s', replace(product_id, k, ''), received_date, unit_cost, qty_received, qty_remaining, COALESCE(origin, '')), ';'
                    ORDER BY product_id, received_date, unit_cost, qty_received)
    INTO part FROM public.product_batches WHERE tenant_id = t;
  fp := fp || 'BATCH ' || part || E'\n';
  SELECT string_agg(format('%s|%s|%s', CASE location_id WHEN w1 THEN 'W1' WHEN w2 THEN 'W2' ELSE '?' END, replace(product_id, k, ''), quantity), ';'
                    ORDER BY location_id = w2, product_id)
    INTO part FROM public.inventory_balances WHERE tenant_id = t;
  fp := fp || 'BAL ' || part || E'\n';
  SELECT string_agg(format('%s|%s|%s|%s|%s', replace(product_id, k, ''), type, quantity, replace(reason, k, ''), left(date, 10)), ';'
                    ORDER BY product_id, type, quantity, reason, left(date, 10))
    INTO part FROM public.movement_log WHERE tenant_id = t;
  fp := fp || 'MOVE ' || part || E'\n';
  SELECT string_agg(format('%s|%s|%s', replace(id, k, ''), stock, "costPrice"), ';' ORDER BY id)
    INTO part FROM public.products WHERE tenant_id = t;
  fp := fp || 'PROD ' || part || E'\n';
  SELECT string_agg(format('%s|%s|%s|%s', replace(r.id, k, ''), jsonb_array_length(COALESCE(r.batch_restores, '[]')), r.cost_reversed,
                           (SELECT string_agg(ri.cost_price::text, ',' ORDER BY ri.line_no) FROM public.sales_return_items ri WHERE ri.return_id = r.id)), ';' ORDER BY r.id)
    INTO part FROM public.sales_returns r WHERE r.tenant_id = t;
  fp := fp || 'RET ' || COALESCE(part, '') || E'\n';
  SELECT string_agg(format('%s|%s|%s|%s|%s|%s', j.reference_type, replace(regexp_replace(j.reference_id, '^ATX-.*$', 'ATX-*'), k, ''), j.date::date, a.code, l.debit, l.credit), ';'
                    ORDER BY j.reference_type, regexp_replace(j.reference_id, '^ATX-.*$', 'ATX-*'), a.code, l.debit, l.credit)
    INTO part FROM public.gl_journals j JOIN public.gl_lines l ON l.journal_id = j.id JOIN public.gl_accounts a ON a.id = l.account_id
   WHERE j.tenant_id = t;
  fp := fp || 'GL ' || COALESCE(part, '');

  RAISE EXCEPTION 'FINGERPRINT % (functions: process_sale %, dispatch_sale %, edit_sale %, void_sale %, unvoid_sale %, process_sales_return %)%',
    md5(fp),
    (SELECT left(md5(prosrc), 8) FROM pg_proc WHERE proname = 'process_sale' AND pronamespace = 'public'::regnamespace),
    (SELECT left(md5(prosrc), 8) FROM pg_proc WHERE proname = 'dispatch_sale' AND pronamespace = 'public'::regnamespace),
    (SELECT left(md5(prosrc), 8) FROM pg_proc WHERE proname = 'edit_sale' AND pronamespace = 'public'::regnamespace),
    (SELECT left(md5(prosrc), 8) FROM pg_proc WHERE proname = 'void_sale' AND pronamespace = 'public'::regnamespace),
    (SELECT left(md5(prosrc), 8) FROM pg_proc WHERE proname = 'unvoid_sale' AND pronamespace = 'public'::regnamespace),
    (SELECT left(md5(prosrc), 8) FROM pg_proc WHERE proname = 'process_sales_return' AND pronamespace = 'public'::regnamespace),
    E'\n' || fp;
END $t$;
