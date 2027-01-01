-- ==============================================================
-- Caller check on six SECURITY DEFINER functions (20270209)
-- ==============================================================
-- One DO block ending in RAISE EXCEPTION ('ALL OK ...' or 'FAIL ...'), so
-- nothing persists. Builds two throwaway shops with fresh ids every run
-- (DELETE is a soft delete on DEV, so a reused id would silently no-op).
-- Calls are made as role authenticated / anon with JWT claims set, as
-- PostgREST does.
-- Run on DEV over MCP execute_sql, or: supabase db query --linked -f <this file>
-- Without 20270209, c1 fails.
--
-- Shop A: owner OA, staff SA. Shop B: owner OB, staff SB. A global admin GA.
--   c1  process_sale: OA naming SB as p_user_id (own shop as p_tenant_id)
--       is refused and writes nothing anywhere
--   c2  edit_sale: OA naming SB cannot rewrite B's bill
--   c3  process_purchase: OA naming SB is refused; nothing in B
--   c4  complete_appointment (calls process_sale): OA naming SB is refused
--   c5  create_order: anon and OA refused for B; OB allowed
--   c6  settle_purchase_payment: anon and OA refused for B; OB allowed
--   c7  resolve_price: anon and OA refused for B; OB gets the price
--   c8  kept: OA's own sale lands in A booked to OA; SA naming OA (same shop,
--       as the till and a replayed queue do) lands in A booked to OA; OA
--       naming SA (the till's PIN cashier) lands in A booked to SA; a global
--       admin still writes into B; OB edits B's bill
--   c9  one signature each, still SECURITY DEFINER, the check present once

CREATE OR REPLACE FUNCTION pg_temp.as_user(p_u text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('sub', p_u, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', p_u, true);
END $$;
CREATE OR REPLACE FUNCTION pg_temp.as_anon() RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('role', 'anon')::text, true);
  PERFORM set_config('request.jwt.claim.sub', '', true);
END $$;
-- A throwaway shop: owner, staff, cash account, one warehouse, no GST,
-- one product (10 in stock, sells at 30), one supplier.
CREATE OR REPLACE FUNCTION pg_temp.mkshop(k text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE t uuid := gen_random_uuid(); u uuid := gen_random_uuid(); s uuid := gen_random_uuid(); w uuid := gen_random_uuid();
BEGIN
  PERFORM set_config('app.restoring', 'on', true);  -- no Main Warehouse from the sign-up trigger (20270309): the test makes its own places
  INSERT INTO public.tenants (id, name, slug, plan, plan_paid_until)
  VALUES (t, 'Caller test ' || k, lower('caller-test-' || k), 'ENTERPRISE', now() + interval '30 days');
  PERFORM set_config('app.restoring', '', true);
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (u::text, 'owner ' || k, t, ARRAY['OWNER']),
                                                              (s::text, 'staff ' || k, t, ARRAY['STAFF']);
  INSERT INTO public.business_profile (id, tenant_id, tax_mode) VALUES (k || 'BP', t, 'NONE');
  INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance, is_default)
  VALUES (k || 'CASH', t, 'Cash', 'CASH', 0, true);
  INSERT INTO public.inventory_locations (id, tenant_id, name, type) VALUES (w, t, 'W', 'WAREHOUSE');
  INSERT INTO public.products (id, tenant_id, name, "costPrice", "sellingPrice", "taxRate", tax_rate)
  VALUES (k || 'P1', t, 'item ' || k, 10, 30, 0, 0);
  INSERT INTO public.inventory_balances (location_id, product_id, quantity, tenant_id) VALUES (w, k || 'P1', 10, t);
  INSERT INTO public.suppliers (id, tenant_id, name) VALUES (k || 'SUP', t, 'supplier ' || k);
  RETURN jsonb_build_object('t', t, 'u', u, 's', s, 'w', w);
END $$;

DO $t$
DECLARE
  tag text := substr(md5(gen_random_uuid()::text), 1, 6);
  ka text := 'CCA' || tag || '-'; kb text := 'CCB' || tag || '-';
  a jsonb; b jsonb; ta uuid; tb uuid; oa text; ob text; sa text; sb text;
  ga text := gen_random_uuid()::text;
  appt uuid := gen_random_uuid();
  d text := to_char(now() AT TIME ZONE 'Asia/Kolkata', 'YYYY-MM-DD');
  err text; got text; n bigint; v numeric;
  ok text[] := '{}';
BEGIN
  a := pg_temp.mkshop(ka); b := pg_temp.mkshop(kb);
  ta := (a->>'t')::uuid; tb := (b->>'t')::uuid; oa := a->>'u'; ob := b->>'u'; sa := a->>'s'; sb := b->>'s';
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (ga, 'admin ' || tag, ta, ARRAY['GLOBAL_ADMIN']);
  INSERT INTO public.appointments (id, tenant_id, start_at, price, service_id)
  VALUES (appt, ta, now(), 30, ka || 'P1');

  -- B's own bill, made by B's owner (used by c2 and c8)
  PERFORM pg_temp.as_user(ob);
  EXECUTE 'SET LOCAL ROLE authenticated';
  PERFORM public.process_sale(p_id => kb || 'S0', p_shop_id => NULL,
    p_items => jsonb_build_array(jsonb_build_object('id', kb || 'P1', 'quantity', 1, 'name', 'x', 'rate', 30)),
    p_total_amount => 30, p_payment_method => 'CASH', p_payment_status => 'PAID', p_date => d,
    p_user_id => ob::uuid, p_tenant_id => tb);
  EXECUTE 'RESET ROLE';

  -- c1
  err := NULL;
  PERFORM pg_temp.as_user(oa);
  EXECUTE 'SET LOCAL ROLE authenticated';
  BEGIN
    PERFORM public.process_sale(p_id => kb || 'S1', p_shop_id => NULL,
      p_items => jsonb_build_array(jsonb_build_object('id', kb || 'P1', 'quantity', 2, 'name', 'x', 'rate', 30)),
      p_total_amount => 60, p_payment_method => 'CASH', p_payment_status => 'PAID', p_date => d,
      p_user_id => sb::uuid, p_tenant_id => ta);
  EXCEPTION WHEN OTHERS THEN err := SQLERRM; END;
  EXECUTE 'RESET ROLE';
  IF err IS DISTINCT FROM 'Access denied' THEN
    RAISE EXCEPTION 'FAIL c1: process_sale naming another shop''s login was not refused (error %, sale row in shop %)', err,
      (SELECT CASE tenant_id WHEN tb THEN 'B' WHEN ta THEN 'A' END FROM public.sales WHERE id = kb || 'S1');
  END IF;
  IF EXISTS (SELECT 1 FROM public.sales WHERE id = kb || 'S1')
     OR (SELECT quantity FROM public.inventory_balances WHERE tenant_id = tb AND product_id = kb || 'P1') <> 9 THEN
    RAISE EXCEPTION 'FAIL c1: something was written';
  END IF;
  ok := ok || 'c1 process_sale naming another shop''s login refused, nothing written'::text;

  -- c2
  err := NULL;
  PERFORM pg_temp.as_user(oa);
  EXECUTE 'SET LOCAL ROLE authenticated';
  BEGIN
    PERFORM public.edit_sale(p_id => kb || 'S0',
      p_items => jsonb_build_array(jsonb_build_object('id', kb || 'P1', 'quantity', 1, 'name', 'x', 'rate', 1)),
      p_total_amount => 1, p_payment_method => 'CASH', p_payment_status => 'PAID', p_paid_amount => 1, p_date => d,
      p_shop_id => NULL, p_user_id => sb::uuid, p_tenant_id => ta);
  EXCEPTION WHEN OTHERS THEN err := SQLERRM; END;
  EXECUTE 'RESET ROLE';
  IF err IS DISTINCT FROM 'Access denied'
     OR (SELECT "totalAmount" FROM public.sales WHERE id = kb || 'S0') <> 30 THEN
    RAISE EXCEPTION 'FAIL c2: edit_sale of another shop''s bill: error %, total now %', err,
      (SELECT "totalAmount" FROM public.sales WHERE id = kb || 'S0');
  END IF;
  ok := ok || 'c2 edit_sale of another shop''s bill refused, bill unchanged'::text;

  -- c3
  err := NULL;
  PERFORM pg_temp.as_user(oa);
  EXECUTE 'SET LOCAL ROLE authenticated';
  BEGIN
    PERFORM public.process_purchase(p_id => kb || 'PU1', p_product_id => kb || 'P1', p_quantity => 5, p_total_amount => 50,
      p_supplier_id => kb || 'SUP', p_payment_type => 'CASH', p_date => d, p_notes => NULL,
      p_user_id => sb, p_location_id => NULL, p_tenant_id => ta);
  EXCEPTION WHEN OTHERS THEN err := SQLERRM; END;
  EXECUTE 'RESET ROLE';
  IF err IS DISTINCT FROM 'Access denied' OR EXISTS (SELECT 1 FROM public.purchases WHERE id = kb || 'PU1') THEN
    RAISE EXCEPTION 'FAIL c3: process_purchase naming another shop''s login: error %', err;
  END IF;
  ok := ok || 'c3 process_purchase naming another shop''s login refused'::text;

  -- c4
  err := NULL;
  PERFORM pg_temp.as_user(oa);
  EXECUTE 'SET LOCAL ROLE authenticated';
  BEGIN
    PERFORM public.complete_appointment(p_appointment_id => appt, p_user_id => sb::uuid,
      p_payment_method => 'CASH', p_paid_amount => 30, p_location_id => NULL, p_date => d);
  EXCEPTION WHEN OTHERS THEN err := SQLERRM; END;
  EXECUTE 'RESET ROLE';
  IF err IS DISTINCT FROM 'Access denied'
     OR EXISTS (SELECT 1 FROM public.sales WHERE appointment_id = appt OR id LIKE 'APT-' || replace(appt::text, '-', '') || '%') THEN
    RAISE EXCEPTION 'FAIL c4: complete_appointment naming another shop''s login: error %', err;
  END IF;
  ok := ok || 'c4 complete_appointment naming another shop''s login refused'::text;

  -- c5
  FOR got IN SELECT unnest(ARRAY['anon', oa]) LOOP
    err := NULL;
    IF got = 'anon' THEN PERFORM pg_temp.as_anon(); EXECUTE 'SET LOCAL ROLE anon';
    ELSE PERFORM pg_temp.as_user(got); EXECUTE 'SET LOCAL ROLE authenticated'; END IF;
    BEGIN
      PERFORM public.create_order(p_tenant_id => tb, p_client_id => NULL, p_client_name => 'x', p_order_type => 'B2B',
        p_price_tier => 'RETAIL', p_items => '[]'::jsonb, p_subtotal => 1, p_discount => 0, p_grand_total => 1,
        p_notes => kb, p_requested_date => NULL, p_created_by => NULL);
    EXCEPTION WHEN OTHERS THEN err := SQLERRM; END;
    EXECUTE 'RESET ROLE';
    IF err IS NULL THEN
      RAISE EXCEPTION 'FAIL c5: create_order into another shop allowed for %', CASE got WHEN 'anon' THEN 'anon' ELSE 'A''s owner' END;
    END IF;
  END LOOP;
  PERFORM pg_temp.as_user(ob);
  EXECUTE 'SET LOCAL ROLE authenticated';
  PERFORM public.create_order(p_tenant_id => tb, p_client_id => NULL, p_client_name => 'x', p_order_type => 'B2B',
    p_price_tier => 'RETAIL', p_items => '[]'::jsonb, p_subtotal => 1, p_discount => 0, p_grand_total => 1,
    p_notes => kb, p_requested_date => NULL, p_created_by => ob);
  EXECUTE 'RESET ROLE';
  IF (SELECT count(*) FROM public.orders WHERE tenant_id = tb) <> 1 THEN
    RAISE EXCEPTION 'FAIL c5: B has % orders, want 1', (SELECT count(*) FROM public.orders WHERE tenant_id = tb);
  END IF;
  ok := ok || 'c5 create_order: anon and another shop refused, own shop allowed'::text;

  -- c6
  FOR got IN SELECT unnest(ARRAY['anon', oa]) LOOP
    err := NULL;
    IF got = 'anon' THEN PERFORM pg_temp.as_anon(); EXECUTE 'SET LOCAL ROLE anon';
    ELSE PERFORM pg_temp.as_user(got); EXECUTE 'SET LOCAL ROLE authenticated'; END IF;
    BEGIN
      PERFORM public.settle_purchase_payment(p_id => kb || 'SPX', p_tenant_id => tb, p_supplier_id => kb || 'SUP',
        p_purchase_id => NULL, p_amount => 7, p_method => 'CASH', p_date => d::date, p_reference_no => NULL, p_note => NULL);
    EXCEPTION WHEN OTHERS THEN err := SQLERRM; END;
    EXECUTE 'RESET ROLE';
    IF err IS NULL THEN
      RAISE EXCEPTION 'FAIL c6: settle_purchase_payment into another shop allowed for %', CASE got WHEN 'anon' THEN 'anon' ELSE 'A''s owner' END;
    END IF;
  END LOOP;
  PERFORM pg_temp.as_user(ob);
  EXECUTE 'SET LOCAL ROLE authenticated';
  PERFORM public.settle_purchase_payment(p_id => kb || 'SP1', p_tenant_id => tb, p_supplier_id => kb || 'SUP',
    p_purchase_id => NULL, p_amount => 7, p_method => 'CASH', p_date => d::date, p_reference_no => NULL, p_note => NULL);
  EXECUTE 'RESET ROLE';
  IF (SELECT string_agg(id, ',') FROM public.supplier_payments WHERE tenant_id = tb) IS DISTINCT FROM kb || 'SP1' THEN
    RAISE EXCEPTION 'FAIL c6: B supplier payments = %', (SELECT string_agg(id, ',') FROM public.supplier_payments WHERE tenant_id = tb);
  END IF;
  ok := ok || 'c6 settle_purchase_payment: anon and another shop refused, own shop allowed'::text;

  -- c7
  FOR got IN SELECT unnest(ARRAY['anon', oa]) LOOP
    err := NULL;
    IF got = 'anon' THEN PERFORM pg_temp.as_anon(); EXECUTE 'SET LOCAL ROLE anon';
    ELSE PERFORM pg_temp.as_user(got); EXECUTE 'SET LOCAL ROLE authenticated'; END IF;
    BEGIN
      v := public.resolve_price(kb || 'P1', 'RETAIL', 1, tb);
    EXCEPTION WHEN OTHERS THEN err := SQLERRM; END;
    EXECUTE 'RESET ROLE';
    IF err IS NULL THEN
      RAISE EXCEPTION 'FAIL c7: resolve_price of another shop answered % for %', v, CASE got WHEN 'anon' THEN 'anon' ELSE 'A''s owner' END;
    END IF;
  END LOOP;
  PERFORM pg_temp.as_user(ob);
  EXECUTE 'SET LOCAL ROLE authenticated';
  v := public.resolve_price(kb || 'P1', 'RETAIL', 1, tb);
  EXECUTE 'RESET ROLE';
  IF v IS DISTINCT FROM 30::numeric THEN
    RAISE EXCEPTION 'FAIL c7: own shop price %, want 30', v;
  END IF;
  ok := ok || 'c7 resolve_price: anon and another shop refused, own shop answered'::text;

  -- c8 kept behaviour
  PERFORM pg_temp.as_user(oa);
  EXECUTE 'SET LOCAL ROLE authenticated';
  PERFORM public.process_sale(p_id => ka || 'S1', p_shop_id => NULL,
    p_items => jsonb_build_array(jsonb_build_object('id', ka || 'P1', 'quantity', 1, 'name', 'x', 'rate', 30)),
    p_total_amount => 30, p_payment_method => 'CASH', p_payment_status => 'PAID', p_date => d,
    p_user_id => oa::uuid, p_tenant_id => ta);
  PERFORM public.process_sale(p_id => ka || 'S3', p_shop_id => NULL,
    p_items => jsonb_build_array(jsonb_build_object('id', ka || 'P1', 'quantity', 1, 'name', 'x', 'rate', 30)),
    p_total_amount => 30, p_payment_method => 'CASH', p_payment_status => 'PAID', p_date => d,
    p_user_id => sa::uuid, p_tenant_id => ta);
  PERFORM public.process_purchase(p_id => ka || 'PU1', p_product_id => ka || 'P1', p_quantity => 5, p_total_amount => 50,
    p_supplier_id => ka || 'SUP', p_payment_type => 'CASH', p_date => d, p_notes => NULL,
    p_user_id => oa, p_location_id => NULL, p_tenant_id => ta);
  EXECUTE 'RESET ROLE';
  PERFORM pg_temp.as_user(sa);
  EXECUTE 'SET LOCAL ROLE authenticated';
  PERFORM public.process_sale(p_id => ka || 'S2', p_shop_id => NULL,
    p_items => jsonb_build_array(jsonb_build_object('id', ka || 'P1', 'quantity', 1, 'name', 'x', 'rate', 30)),
    p_total_amount => 30, p_payment_method => 'CASH', p_payment_status => 'PAID', p_date => d,
    p_user_id => oa::uuid, p_tenant_id => ta);
  EXECUTE 'RESET ROLE';
  PERFORM pg_temp.as_user(ga);
  EXECUTE 'SET LOCAL ROLE authenticated';
  PERFORM public.process_sale(p_id => kb || 'S2', p_shop_id => NULL,
    p_items => jsonb_build_array(jsonb_build_object('id', kb || 'P1', 'quantity', 1, 'name', 'x', 'rate', 30)),
    p_total_amount => 30, p_payment_method => 'CASH', p_payment_status => 'PAID', p_date => d,
    p_user_id => ga::uuid, p_tenant_id => tb);
  EXECUTE 'RESET ROLE';
  PERFORM pg_temp.as_user(ob);
  EXECUTE 'SET LOCAL ROLE authenticated';
  PERFORM public.edit_sale(p_id => kb || 'S0',
    p_items => jsonb_build_array(jsonb_build_object('id', kb || 'P1', 'quantity', 2, 'name', 'x', 'rate', 30)),
    p_total_amount => 60, p_payment_method => 'CASH', p_payment_status => 'PAID', p_paid_amount => 60, p_date => d,
    p_shop_id => NULL, p_user_id => ob::uuid, p_tenant_id => tb);
  EXECUTE 'RESET ROLE';
  SELECT string_agg(replace(id, ka, '') || ':' || CASE tenant_id WHEN ta THEN 'A' WHEN tb THEN 'B' END || ':'
                    || CASE "bookedBy" WHEN oa THEN 'OA' WHEN sa THEN 'SA' WHEN ga THEN 'GA' WHEN ob THEN 'OB' ELSE '?' END, ' ' ORDER BY id)
    INTO got FROM public.sales WHERE id IN (ka || 'S1', ka || 'S2', ka || 'S3');
  IF got IS DISTINCT FROM 'S1:A:OA S2:A:OA S3:A:SA' THEN
    RAISE EXCEPTION 'FAIL c8: own-shop sales %', got;
  END IF;
  IF (SELECT tenant_id FROM public.sales WHERE id = kb || 'S2') IS DISTINCT FROM tb
     OR (SELECT "totalAmount" FROM public.sales WHERE id = kb || 'S0') <> 60
     OR (SELECT tenant_id FROM public.purchases WHERE id = ka || 'PU1') IS DISTINCT FROM ta
     OR (SELECT quantity FROM public.inventory_balances WHERE tenant_id = ta AND product_id = ka || 'P1') <> 12
     OR (SELECT quantity FROM public.inventory_balances WHERE tenant_id = tb AND product_id = kb || 'P1') <> 7 THEN
    RAISE EXCEPTION 'FAIL c8: admin sale / owner edit / own purchase / stock not as expected';
  END IF;
  ok := ok || 'c8 own sale, same-shop login named (till / replay), own purchase, global admin, own edit all kept'::text;

  -- c9
  SELECT count(*) INTO n FROM pg_proc p
   WHERE p.pronamespace = 'public'::regnamespace
     AND p.proname IN ('process_sale', 'edit_sale', 'process_purchase', 'create_order', 'settle_purchase_payment', 'resolve_price')
     AND p.prosecdef
     AND (p.prosrc LIKE '%caller check (20270209)%' OR p.prosrc ~ 'current_tenant_id\(\)')
     AND (length(p.prosrc) - length(replace(p.prosrc, 'caller check (20270209)', ''))) <= length('caller check (20270209)');
  IF n <> 6 OR (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace
                 AND proname IN ('process_sale', 'edit_sale', 'process_purchase', 'create_order', 'settle_purchase_payment', 'resolve_price')) <> 6 THEN
    RAISE EXCEPTION 'FAIL c9: signatures / SECURITY DEFINER / check not as expected (% of 6)', n;
  END IF;
  ok := ok || 'c9 one signature each, SECURITY DEFINER, check present once'::text;

  RAISE EXCEPTION 'ALL OK (rolled back, % checks): %', cardinality(ok), array_to_string(ok, ' || ');
END
$t$;
