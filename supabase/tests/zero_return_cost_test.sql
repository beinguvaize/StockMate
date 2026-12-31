-- A return worth 0.00 puts its cost back in the ledger too (20270301). One DO block ending in
-- RAISE EXCEPTION ('ALL OK ...' or 'FAIL ...'): nothing persists. Local replay, with or without 20270253.
DO $t$
DECLARE
  t uuid := gen_random_uuid(); u uuid := gen_random_uuid(); r text; w text; c record; n int;
  -- the journal of one return, "account debit/credit", or - when there is none
  j text := $q$SELECT COALESCE(string_agg(a.code || ' ' || round(COALESCE(l.debit, 0), 2) || '/' || round(COALESCE(l.credit, 0), 2), ', ' ORDER BY a.code), '-')
                 FROM public.gl_journals g JOIN public.gl_lines l ON l.journal_id = g.id JOIN public.gl_accounts a ON a.id = l.account_id
                WHERE g.tenant_id = $1 AND g.reference_type = 'SALE_RETURN' AND g.reference_id = $2$q$;
  -- cost of goods and revenue: ledger against profit report
  k text := $q$SELECT string_agg(x.v, ' ') FROM (
                 SELECT round(sum(CASE WHEN a.code = '5000' THEN l.debit - l.credit ELSE 0 END), 2) || '/' || round(sum(CASE WHEN a.code = '4000' THEN l.credit - l.debit ELSE 0 END), 2) AS v
                   FROM public.gl_journals g JOIN public.gl_lines l ON l.journal_id = g.id JOIN public.gl_accounts a ON a.id = l.account_id WHERE g.tenant_id = $1) x$q$;
  p text := $q$SELECT x.cogs::numeric(14,2) || '/' || x.revenue_net::numeric(14,2)
                 FROM public.get_pl_ranged($1, DATE '2026-12-01', DATE '2026-12-31') x$q$;
BEGIN
  INSERT INTO public.tenants (id, name, plan, status) VALUES (t, 'zero return', 'PRO', 'ACTIVE');
  INSERT INTO public.gl_accounts (tenant_id, code, name, type, category, normal_balance)
  SELECT t, v.c, v.c, v.y, v.y, v.n FROM (VALUES ('1000', 'ASSET', 'DEBIT'), ('1100', 'ASSET', 'DEBIT'), ('1200', 'ASSET', 'DEBIT'), ('1250', 'ASSET', 'DEBIT'), ('1300', 'ASSET', 'DEBIT'), ('2000', 'LIABILITY', 'CREDIT'),
    ('2200', 'LIABILITY', 'CREDIT'), ('4000', 'REVENUE', 'CREDIT'), ('5000', 'EXPENSE', 'DEBIT')) v(c, y, n) WHERE NOT EXISTS (SELECT 1 FROM public.gl_accounts WHERE tenant_id = t);
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (u::text, 'owner', t, ARRAY['OWNER']);
  INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance, is_default) VALUES ('ZRC-CASH', t, 'Cash', 'CASH', 0, true);
  INSERT INTO public.inventory_locations (id, tenant_id, name, type) VALUES (gen_random_uuid(), t, 'Main', 'WAREHOUSE');
  INSERT INTO public.products (id, tenant_id, name, "sellingPrice", "costPrice", stock) VALUES ('ZRC-P', t, 'item', 100, 6, 0), ('ZRC-F', t, 'free', 10, 0, 0);
  INSERT INTO public.clients (id, tenant_id, name) VALUES ('ZRC-C', t, 'Test client');
  UPDATE public.business_profile SET tax_mode = 'EXCLUSIVE' WHERE tenant_id = t;
  IF NOT FOUND THEN INSERT INTO public.business_profile (id, tenant_id, tax_mode) VALUES ('ZRC-BP', t, 'EXCLUSIVE'); END IF;
  PERFORM set_config('request.jwt.claims', jsonb_build_object('sub', u, 'role', 'authenticated')::text, true), set_config('request.jwt.claim.sub', u::text, true);

  -- bills of 5 x 100 + 18%: S1 walk-in, S2 a customer, S3 goods without a cost, S4 walk-in
  FOR c IN SELECT * FROM (VALUES ('ZRC-S1', NULL, 'ZRC-P'), ('ZRC-S2', 'ZRC-C', 'ZRC-P'), ('ZRC-S3', NULL, 'ZRC-F'), ('ZRC-S4', NULL, 'ZRC-P')) v(id, cl, pr) LOOP
    PERFORM public.process_sale(p_id => c.id, p_shop_id => c.cl, p_items => jsonb_build_array(jsonb_build_object('id', c.pr, 'name', 'item', 'quantity', 5, 'rate', 100, 'taxRate', 18)),
      p_total_amount => 590, p_payment_method => 'CASH', p_payment_status => 'PAID', p_date => '2026-12-01', p_user_id => u, p_tenant_id => t, p_paid_amount => 590);
  END LOOP;
  -- R1, R2, R3: 2 units at 0.00; R4: one unit at its full value
  FOR c IN SELECT * FROM (VALUES ('ZRC-R1', 'ZRC-S1', NULL, 'ZRC-P', 2, 0), ('ZRC-R2', 'ZRC-S2', 'ZRC-C', 'ZRC-P', 2, 0), ('ZRC-R3', 'ZRC-S3', NULL, 'ZRC-F', 2, 0),
                                 ('ZRC-R4', 'ZRC-S4', NULL, 'ZRC-P', 1, 118)) v(id, sale, cl, pr, q, tot) LOOP
    PERFORM public.process_sales_return(p_id => c.id, p_tenant_id => t, p_sale_id => c.sale, p_invoice_id => NULL, p_client_id => c.cl, p_client_name => NULL,
      p_items => jsonb_build_array(jsonb_build_object('id', c.pr, 'name', 'item', 'quantity', c.q, 'rate', 100, 'taxRate', 18)),
      p_total_amount => c.tot, p_reason => 't', p_date => DATE '2026-12-05');
  END LOOP;
  SELECT string_agg(x.id || ' ' || x.total_amount || ' cost ' || round(i.v, 2), ', ' ORDER BY x.id) INTO r FROM public.sales_returns x,
    LATERAL (SELECT sum(quantity * COALESCE(cost_price, 0)) AS v FROM public.sales_return_items WHERE return_id = x.id) i WHERE x.tenant_id = t;
  IF r <> 'ZRC-R1 0 cost 12.00, ZRC-R2 0 cost 12.00, ZRC-R3 0 cost 0.00, ZRC-R4 118 cost 6.00' THEN RAISE EXCEPTION 'FAIL setup: %', r; END IF;

  -- 1, 2: cost only, walk-in and customer. 3: no cost, no journal. 4: a full return as before.
  FOR c IN SELECT * FROM (VALUES (1, 'ZRC-R1', '1200 12.00/0.00, 5000 0.00/12.00'), (2, 'ZRC-R2', '1200 12.00/0.00, 5000 0.00/12.00'), (3, 'ZRC-R3', '-'),
                                 (4, 'ZRC-R4', '1000 0.00/118.00, 1200 6.00/0.00, 2200 18.00/0.00, 4000 100.00/0.00, 5000 0.00/6.00')) v(no, id, want) LOOP
    EXECUTE j INTO r USING t, c.id;
    IF r <> c.want THEN RAISE EXCEPTION 'FAIL %: %', c.no, r; END IF;
  END LOOP;
  SELECT count(*) INTO n FROM public.gl_journals WHERE tenant_id = t AND reference_type = 'SALE_RETURN' AND reference_id = 'ZRC-R3';
  IF n <> 0 THEN RAISE EXCEPTION 'FAIL 3: an empty journal'; END IF;

  -- 5: ledger and profit report agree on cost and revenue
  EXECUTE k INTO r USING t; EXECUTE p INTO w USING t;
  IF r IS DISTINCT FROM w OR r <> '60.00/1900.00' THEN RAISE EXCEPTION 'FAIL 5: ledger %, report %', r, w; END IF;

  -- 6: written again, still one journal
  UPDATE public.sales_returns SET reason = 'again' WHERE id = 'ZRC-R1';
  PERFORM public.gl_post_sales_return_row(x) FROM public.sales_returns x WHERE x.id = 'ZRC-R1';
  EXECUTE j INTO r USING t, 'ZRC-R1';
  IF r <> '1200 12.00/0.00, 5000 0.00/12.00' THEN RAISE EXCEPTION 'FAIL 6: %', r; END IF;

  -- 7: out of the books with its voided bill, and back with it
  UPDATE public.sales SET voided_at = now() WHERE id = 'ZRC-S1';
  EXECUTE j INTO r USING t, 'ZRC-R1';
  IF r <> '-' THEN RAISE EXCEPTION 'FAIL 7 void: %', r; END IF;
  EXECUTE k INTO r USING t; EXECUTE p INTO w USING t;
  IF r IS DISTINCT FROM w THEN RAISE EXCEPTION 'FAIL 7 void: ledger %, report %', r, w; END IF;
  UPDATE public.sales SET voided_at = NULL WHERE id = 'ZRC-S1';
  EXECUTE j INTO r USING t, 'ZRC-R1';
  IF r <> '1200 12.00/0.00, 5000 0.00/12.00' THEN RAISE EXCEPTION 'FAIL 7 unvoid: %', r; END IF;

  -- 8: a restore posts nothing
  DELETE FROM public.gl_journals WHERE tenant_id = t AND reference_type = 'SALE_RETURN' AND reference_id = 'ZRC-R2';
  PERFORM set_config('app.restoring', 'on', true);
  UPDATE public.sales_returns SET reason = 'restored' WHERE id = 'ZRC-R2';
  PERFORM set_config('app.restoring', '', true);
  EXECUTE j INTO r USING t, 'ZRC-R2';
  IF r <> '-' THEN RAISE EXCEPTION 'FAIL 8: %', r; END IF;
  UPDATE public.sales_returns SET reason = 'after' WHERE id = 'ZRC-R2';

  -- 9: undone, its journal goes and the two still agree
  PERFORM public.reverse_sales_return('ZRC-R1', t);
  EXECUTE j INTO r USING t, 'ZRC-R1';
  IF r <> '-' THEN RAISE EXCEPTION 'FAIL 9: %', r; END IF;
  EXECUTE k INTO r USING t; EXECUTE p INTO w USING t;
  IF r IS DISTINCT FROM w OR r <> '72.00/1900.00' THEN RAISE EXCEPTION 'FAIL 9: ledger %, report %', r, w; END IF;

  -- 10: every journal balances
  SELECT count(*) INTO n FROM (SELECT l.journal_id FROM public.gl_lines l WHERE l.tenant_id = t GROUP BY 1 HAVING round(sum(l.debit) - sum(l.credit), 2) <> 0) x;
  IF n <> 0 THEN RAISE EXCEPTION 'FAIL 10: % journals do not balance', n; END IF;
  SET CONSTRAINTS ALL IMMEDIATE;
  RAISE EXCEPTION 'ALL OK zero_return_cost';
END $t$;
