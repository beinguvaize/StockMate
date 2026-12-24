-- ==============================================================
-- Creating orders and saving tier prices (20270246)
-- ==============================================================
-- One DO block ending in RAISE EXCEPTION ('ALL OK ...' or 'FAIL ...'), so
-- nothing persists. Two throwaway shops, fresh ids. Calls run as role
-- authenticated with JWT claims, named arguments as the web sends them.
--   c1  first order of a shop: ORD-0001, DRAFT, own shop, values as sent
--   c2  numbers run per shop: the other shop starts at ORD-0001 too
--   c3  a removed order's number is not used again; past 9999 it is not cut;
--       a number typed in another form is left out of the count
--   c4  another shop, no shop (NULL), a signed-in user with no login row and
--       anon are refused, nothing written
--   c5  empty optional values: defaults, no error
--   c6  the new order moves on: DRAFT to CONFIRMED (advance_order_status)
--   c7  price save as the web does it (onConflict): the second save changes
--       the price, one row; another quantity is its own row; the other shop
--       has its own price; a plain duplicate is refused
--   c8  one signature, SECURITY DEFINER, fixed search_path, grants
--   c9  orders and price_lists are in the shop backup and restore

DO $t$
DECLARE
  k text := 'CO' || substr(md5(clock_timestamp()::text || random()::text), 1, 8);
  ta uuid := gen_random_uuid(); tb uuid := gen_random_uuid();
  ua text := gen_random_uuid()::text; ub text := gen_random_uuid()::text; un text := gen_random_uuid()::text;
  a uuid; o record; err text; n int; i int; x record; ok text[] := '{}';
  sig constant text := 'public.create_order(uuid,text,text,text,text,jsonb,numeric,numeric,numeric,text,date,text)';
BEGIN
  INSERT INTO public.tenants (id, name, slug, plan, plan_paid_until) VALUES
    (ta, 'Order test A ' || k, lower('order-a-' || k), 'ENTERPRISE', now() + interval '30 days'),
    (tb, 'Order test B ' || k, lower('order-b-' || k), 'ENTERPRISE', now() + interval '30 days');
  INSERT INTO public.users (id, name, tenant_id, roles, status) VALUES
    (ua, 'a', ta, ARRAY['OWNER'], 'ACTIVE'), (ub, 'b', tb, ARRAY['OWNER'], 'ACTIVE');

  -- c1
  PERFORM set_config('request.jwt.claims', json_build_object('sub', ua, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', ua, true);
  EXECUTE 'SET LOCAL ROLE authenticated';
  a := public.create_order(p_tenant_id => ta, p_client_id => k || 'CL', p_client_name => 'Client', p_order_type => 'b2b',
    p_price_tier => 'wholesale', p_items => '[{"id":"P1","quantity":2}]'::jsonb, p_subtotal => 200, p_discount => 10,
    p_grand_total => 190, p_notes => 'n', p_requested_date => '2026-12-31', p_created_by => 'a');
  EXECUTE 'RESET ROLE';
  SELECT * INTO o FROM public.orders WHERE id = a;
  IF o.order_number <> 'ORD-0001' OR o.status <> 'DRAFT' OR o.tenant_id <> ta OR o.client_id <> k || 'CL' OR o.client_name <> 'Client'
     OR o.order_type <> 'B2B' OR o.price_tier <> 'WHOLESALE' OR o.items <> '[{"id":"P1","quantity":2}]'::jsonb
     OR o.subtotal <> 200 OR o.discount <> 10 OR o.grand_total <> 190 OR o.notes <> 'n'
     OR o.requested_date <> '2026-12-31' OR o.created_by <> 'a' THEN
    RAISE EXCEPTION 'FAIL c1: %', to_jsonb(o);
  END IF;
  ok := ok || 'c1 first order ORD-0001'::text;

  -- c2
  PERFORM set_config('request.jwt.claims', json_build_object('sub', ub, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', ub, true);
  EXECUTE 'SET LOCAL ROLE authenticated';
  a := public.create_order(tb, NULL, 'B', 'B2B', 'RETAIL', '[]', 0, 0, 0, NULL, NULL, NULL);
  EXECUTE 'RESET ROLE';
  IF (SELECT order_number FROM public.orders WHERE id = a) <> 'ORD-0001' THEN RAISE EXCEPTION 'FAIL c2'; END IF;
  ok := ok || 'c2 each shop has its own numbers'::text;

  -- c3
  PERFORM set_config('request.jwt.claims', json_build_object('sub', ua, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', ua, true);
  a := public.create_order(ta, NULL, 'x', 'B2B', 'RETAIL', '[]', 0, 0, 0, NULL, NULL, NULL);
  UPDATE public.orders SET deleted_at = now() WHERE id = a;
  a := public.create_order(ta, NULL, 'x', 'B2B', 'RETAIL', '[]', 0, 0, 0, NULL, NULL, NULL);
  IF (SELECT order_number FROM public.orders WHERE id = a) <> 'ORD-0003' THEN
    RAISE EXCEPTION 'FAIL c3: after a removed ORD-0002 comes %', (SELECT order_number FROM public.orders WHERE id = a);
  END IF;
  UPDATE public.orders SET order_number = 'ORD-9999' WHERE id = a;
  a := public.create_order(ta, NULL, 'x', 'B2B', 'RETAIL', '[]', 0, 0, 0, NULL, NULL, NULL);
  UPDATE public.orders SET order_number = 'SPECIAL-77777' WHERE tenant_id = ta AND order_number = 'ORD-0001';
  PERFORM public.create_order(ta, NULL, 'x', 'B2B', 'RETAIL', '[]', 0, 0, 0, NULL, NULL, NULL);
  IF (SELECT array_agg(order_number ORDER BY order_number) FROM public.orders WHERE tenant_id = ta)
     <> ARRAY['ORD-0002', 'ORD-10000', 'ORD-10001', 'ORD-9999', 'SPECIAL-77777'] THEN
    RAISE EXCEPTION 'FAIL c3: numbers %', (SELECT array_agg(order_number ORDER BY order_number) FROM public.orders WHERE tenant_id = ta);
  END IF;
  ok := ok || 'c3 removed numbers not reused; 9999 is followed by 10000'::text;

  -- c4
  SELECT count(*) INTO n FROM public.orders;
  FOR x IN SELECT * FROM (VALUES (ua, 'authenticated', tb), (ua, 'authenticated', NULL::uuid), (un, 'authenticated', ta), (un, 'anon', ta)) v(u, r, t) LOOP
    PERFORM set_config('request.jwt.claims', json_build_object('sub', x.u, 'role', x.r)::text, true);
    PERFORM set_config('request.jwt.claim.sub', x.u, true);
    EXECUTE format('SET LOCAL ROLE %I', x.r);
    err := NULL;
    BEGIN PERFORM public.create_order(x.t, NULL, 'x', 'B2B', 'RETAIL', '[]', 0, 0, 0, NULL, NULL, NULL);
    EXCEPTION WHEN OTHERS THEN err := SQLSTATE; END;
    EXECUTE 'RESET ROLE';
    IF err IS DISTINCT FROM '42501' THEN RAISE EXCEPTION 'FAIL c4: % for shop % got %', x.r, x.t, err; END IF;
  END LOOP;
  IF (SELECT count(*) FROM public.orders) <> n THEN RAISE EXCEPTION 'FAIL c4: a refused call wrote an order'; END IF;
  ok := ok || 'c4 other shop, no shop, no login row, anon: refused'::text;

  -- c5, c6
  PERFORM set_config('request.jwt.claims', json_build_object('sub', ub, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', ub, true);
  EXECUTE 'SET LOCAL ROLE authenticated';
  a := public.create_order(tb, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL);
  PERFORM public.advance_order_status(p_order_id => a, p_status => 'CONFIRMED', p_tenant_id => tb);
  EXECUTE 'RESET ROLE';
  SELECT * INTO o FROM public.orders WHERE id = a;
  IF o.order_type <> 'B2B' OR o.price_tier <> 'RETAIL' OR o.items <> '[]'::jsonb OR o.grand_total <> 0 OR o.client_name <> '' OR o.order_number <> 'ORD-0002' THEN
    RAISE EXCEPTION 'FAIL c5: %', to_jsonb(o);
  END IF;
  IF o.status <> 'CONFIRMED' THEN RAISE EXCEPTION 'FAIL c6: %', o.status; END IF;
  ok := ok || 'c5 empty values'::text || 'c6 moves to CONFIRMED'::text;

  -- c7
  FOR i IN 1..4 LOOP
    PERFORM set_config('request.jwt.claims', json_build_object('sub', CASE WHEN i = 4 THEN ub ELSE ua END, 'role', 'authenticated')::text, true);
    PERFORM set_config('request.jwt.claim.sub', CASE WHEN i = 4 THEN ub ELSE ua END, true);
    EXECUTE 'SET LOCAL ROLE authenticated';
    INSERT INTO public.price_lists (tenant_id, product_id, tier, min_qty, price, updated_at)
    VALUES (CASE WHEN i = 4 THEN tb ELSE ta END, k || 'P1', 'WHOLESALE', CASE WHEN i = 3 THEN 10 ELSE 1 END, 100 + i, now())
    ON CONFLICT (tenant_id, tier, product_id, min_qty)
    DO UPDATE SET price = excluded.price, updated_at = excluded.updated_at;
    EXECUTE 'RESET ROLE';
  END LOOP;
  IF (SELECT array_agg(price::int ORDER BY price) FROM public.price_lists WHERE product_id = k || 'P1') <> ARRAY[102, 103, 104] THEN
    RAISE EXCEPTION 'FAIL c7: %', (SELECT array_agg(price ORDER BY price) FROM public.price_lists WHERE product_id = k || 'P1');
  END IF;
  err := NULL;
  BEGIN INSERT INTO public.price_lists (tenant_id, product_id, tier, min_qty, price) VALUES (ta, k || 'P1', 'WHOLESALE', 1, 5);
  EXCEPTION WHEN unique_violation THEN err := 'dup'; END;
  IF err IS NULL THEN RAISE EXCEPTION 'FAIL c7: a second price for the same quantity was accepted'; END IF;
  ok := ok || 'c7 price save updates one row; duplicate refused'::text;

  -- c8
  SELECT count(*) INTO n FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = 'create_order';
  IF n <> 1 OR NOT (SELECT prosecdef AND proconfig = ARRAY['search_path=public'] FROM pg_proc WHERE oid = sig::regprocedure)
     OR has_function_privilege('anon', sig, 'EXECUTE')
     OR NOT has_function_privilege('authenticated', sig, 'EXECUTE') OR NOT has_function_privilege('service_role', sig, 'EXECUTE')
     OR EXISTS (SELECT 1 FROM pg_proc p, aclexplode(p.proacl) e WHERE p.oid = sig::regprocedure AND e.grantee = 0) THEN
    RAISE EXCEPTION 'FAIL c8: signatures %, or its settings or grants', n;
  END IF;
  ok := ok || 'c8 one signature, definer, search_path, grants'::text;

  -- c9
  SELECT count(*) INTO n FROM public.shop_backup_tables() WHERE table_name IN ('orders', 'price_lists') AND mode = 'RESTORE';
  IF n <> 2 THEN RAISE EXCEPTION 'FAIL c9: % of 2 tables in the shop restore', n; END IF;
  ok := ok || 'c9 in backup and restore'::text;

  RAISE EXCEPTION 'ALL OK (rolled back): %', array_to_string(ok, ' | ');
END $t$;
