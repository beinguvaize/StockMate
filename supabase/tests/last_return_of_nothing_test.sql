-- A last return worth nothing is saved, without a refund (20270298). One DO block ending in
-- RAISE EXCEPTION ('ALL OK ...' or 'FAIL ...'): nothing persists. Local replay with 20270295 in.
DO $t$
DECLARE
  t uuid := gen_random_uuid(); u uuid := gen_random_uuid(); m text; r text; i int;
BEGIN
  INSERT INTO public.tenants (id, name, slug) VALUES (t, 'last return', 'lr-' || left(t::text, 8));
  INSERT INTO public.gl_accounts (tenant_id, code, name, type, category, normal_balance)
  SELECT t, c, c, y, y, n FROM (VALUES ('1000', 'ASSET', 'DEBIT'), ('1100', 'ASSET', 'DEBIT'), ('1200', 'ASSET', 'DEBIT'), ('1300', 'ASSET', 'DEBIT'), ('2000', 'LIABILITY', 'CREDIT'),
    ('2200', 'LIABILITY', 'CREDIT'), ('4000', 'REVENUE', 'CREDIT'), ('5000', 'EXPENSE', 'DEBIT')) x(c, y, n) WHERE NOT EXISTS (SELECT 1 FROM public.gl_accounts WHERE tenant_id = t);
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (u::text, 'owner', t, ARRAY['OWNER']);
  INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance, is_default) VALUES ('LRN-CASH', t, 'Cash', 'CASH', 0, true);
  INSERT INTO public.inventory_locations (id, tenant_id, name, type) VALUES (gen_random_uuid(), t, 'Main', 'WAREHOUSE');
  INSERT INTO public.products (id, tenant_id, name, "sellingPrice", "costPrice", stock) VALUES ('LRN-P', t, 'bead', 0.005, 0, 0);
  INSERT INTO public.clients (id, tenant_id, name) VALUES ('LRN-C', t, 'Test client');
  UPDATE public.business_profile SET tax_mode = 'NONE' WHERE tenant_id = t;
  IF NOT FOUND THEN INSERT INTO public.business_profile (id, tenant_id, tax_mode) VALUES ('LRN-BP', t, 'NONE'); END IF;
  PERFORM set_config('request.jwt.claims', jsonb_build_object('sub', u, 'role', 'authenticated')::text, true), set_config('request.jwt.claim.sub', u::text, true);

  -- 10 at 0.005 is 0.05; five single returns of 0.01 give all of it back, the rest is worth 0
  PERFORM public.process_sale(p_id => 'LRN-S', p_shop_id => 'LRN-C', p_items => '[{"id":"LRN-P","name":"bead","quantity":10,"rate":0.005,"taxRate":0}]', p_total_amount => 0.05,
    p_payment_method => 'CASH', p_payment_status => 'PAID', p_date => '2026-12-01', p_user_id => u, p_tenant_id => t, p_paid_amount => 0.05);
  FOR i IN 1..6 LOOP
    PERFORM public.process_sales_return(p_id => 'LRN-R' || i, p_tenant_id => t, p_sale_id => 'LRN-S', p_invoice_id => NULL, p_client_id => 'LRN-C', p_client_name => NULL,
      p_items => jsonb_build_array(jsonb_build_object('id', 'LRN-P', 'name', 'bead', 'quantity', CASE WHEN i = 6 THEN 5 ELSE 1 END, 'rate', 0.005, 'taxRate', 0)),
      p_total_amount => 0.01, p_reason => 't', p_date => DATE '2026-12-05', p_refund_amount => 0.01, p_refund_method => 'CASH');
  END LOOP;
  SELECT format('%s returns, %s back, %s refunds of %s', count(*), sum(x.total_amount), count(f.id), sum(f.amount)) INTO r
    FROM public.sales_returns x LEFT JOIN public.client_refunds f ON f.return_id = x.id WHERE x.sale_id = 'LRN-S';
  IF r <> '6 returns, 0.05 back, 5 refunds of 0.05' THEN RAISE EXCEPTION 'FAIL 1: %', r; END IF;

  -- an amount of 0 that a person enters is refused in words, as before
  BEGIN
    PERFORM public._client_refund_insert('LRN-X', t, 'LRN-C', NULL, 0, 'CASH', DATE '2026-12-05', NULL, NULL, 'RETURN');
    RAISE EXCEPTION 'FAIL 2: 0 was taken';
  EXCEPTION WHEN invalid_parameter_value THEN
    GET STACKED DIAGNOSTICS m = PG_EXCEPTION_HINT;
    IF m <> 'REFUND_AMOUNT' THEN RAISE EXCEPTION 'FAIL 2: %', m; END IF;
  END;
  RAISE EXCEPTION 'ALL OK last_return_of_nothing';
END $t$;
