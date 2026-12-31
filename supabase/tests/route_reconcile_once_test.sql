-- ==============================================================
-- 20270218: a trip is ended once; a return is capped by the van
-- ==============================================================
-- One DO block ending in RAISE EXCEPTION: always rolls back. DEV only.
--   c1  returning more than the van holds is refused, naming the item;
--       nothing moves and the route stays open
--   c2  two lines for one product are added up before the check
--   c3  a return within the van's stock goes through: van down, warehouse
--       up, route RECONCILED with its cash
--   c4  ending the same trip again is refused; cash and stock unchanged

CREATE OR REPLACE FUNCTION pg_temp.eqt(p_label text, p_got text, p_want text) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  IF p_got IS DISTINCT FROM p_want THEN
    RAISE EXCEPTION 'FAIL %: got % want %', p_label, p_got, p_want;
  END IF;
END $$;

CREATE OR REPLACE FUNCTION pg_temp.try_sql(p_sql text) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE v_msg text;
BEGIN
  EXECUTE p_sql;
  RETURN NULL;
EXCEPTION WHEN others THEN
  GET STACKED DIAGNOSTICS v_msg = MESSAGE_TEXT;
  RETURN v_msg;
END $$;

DO $t$
DECLARE
  tag text := substr(md5(gen_random_uuid()::text), 1, 8);
  tA  uuid := gen_random_uuid();  uA uuid := gen_random_uuid();
  vLoc uuid := gen_random_uuid(); wLoc uuid := gen_random_uuid();
  rt  text := 'RT' || tag;  pr text := 'PR' || tag;
  r   text;
  ok  text[] := '{}';
  q   numeric;
BEGIN
  INSERT INTO public.tenants (id, name, slug, plan, status) VALUES (tA, 'rr test ' || tag, 'rr-' || tag, 'PRO', 'ACTIVE');
  PERFORM set_config('app.restoring', 'on', true);
  INSERT INTO public.users (id, name, tenant_id, roles, status) VALUES (uA::text, 'owner', tA, ARRAY['OWNER'], 'ACTIVE');
  INSERT INTO public.products (id, tenant_id, name) VALUES (pr, tA, 'Test rice 5 kg');
  INSERT INTO public.inventory_locations (id, tenant_id, name, type, reference_id, created_at) VALUES
    (wLoc, tA, 'Main', 'WAREHOUSE', NULL, now() - interval '1 day'),
    (vLoc, tA, 'Van', 'VEHICLE', 'VH' || tag, now());
  INSERT INTO public.inventory_balances (product_id, location_id, quantity, tenant_id) VALUES (pr, vLoc, 10, tA), (pr, wLoc, 100, tA);
  INSERT INTO public.routes (id, tenant_id, status, date, "vehicleId", "driverId") VALUES (rt, tA, 'IN_TRANSIT', to_char(now(), 'YYYY-MM-DD'), 'VH' || tag, uA::text);
  PERFORM set_config('app.restoring', '', true);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', uA, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', uA::text, true);

  -- c1
  r := pg_temp.try_sql(format('SELECT public.reconcile_vehicle_route(%L, 100, %L::jsonb, 500, %L)', rt, json_build_array(json_build_object('productId', pr, 'quantity', 50)), tA));
  PERFORM pg_temp.eqt('c1 refused, names the item', (r LIKE 'More is being returned than the van holds: Test rice 5 kg (returning 50, the van has 10)%')::text, 'true');
  PERFORM pg_temp.eqt('c1 warehouse unchanged', (SELECT quantity::text FROM public.inventory_balances WHERE location_id = wLoc AND product_id = pr), '100');
  PERFORM pg_temp.eqt('c1 route still open', (SELECT status FROM public.routes WHERE id = rt), 'IN_TRANSIT');
  ok := ok || 'c1: over-return refused naming the item, nothing moved'::text;

  -- c2
  r := pg_temp.try_sql(format('SELECT public.reconcile_vehicle_route(%L, 100, %L::jsonb, 500, %L)', rt,
        json_build_array(json_build_object('productId', pr, 'quantity', 6), json_build_object('productId', pr, 'quantity', 6)), tA));
  PERFORM pg_temp.eqt('c2 6+6 > 10 refused', (r LIKE 'More is being returned than the van holds:%(returning 12, the van has 10)%')::text, 'true');
  ok := ok || 'c2: lines for one product are added up'::text;

  -- c3
  r := pg_temp.try_sql(format('SELECT public.reconcile_vehicle_route(%L, 100, %L::jsonb, 500, %L)', rt, json_build_array(json_build_object('productId', pr, 'quantity', 4)), tA));
  PERFORM pg_temp.eqt('c3 ok', r, NULL);
  PERFORM pg_temp.eqt('c3 van', (SELECT quantity::text FROM public.inventory_balances WHERE location_id = vLoc AND product_id = pr), '6');
  PERFORM pg_temp.eqt('c3 warehouse', (SELECT quantity::text FROM public.inventory_balances WHERE location_id = wLoc AND product_id = pr), '104');
  PERFORM pg_temp.eqt('c3 route', (SELECT status || ' ' || actual_cash::text FROM public.routes WHERE id = rt), 'RECONCILED 500');
  ok := ok || 'c3: a fair return moves van -> warehouse and ends the trip'::text;

  -- c4
  r := pg_temp.try_sql(format('SELECT public.reconcile_vehicle_route(%L, 100, %L::jsonb, 999, %L)', rt, json_build_array(json_build_object('productId', pr, 'quantity', 1)), tA));
  PERFORM pg_temp.eqt('c4 refused', (r LIKE 'This trip is already ended (route %')::text, 'true');
  PERFORM pg_temp.eqt('c4 cash kept', (SELECT actual_cash::text FROM public.routes WHERE id = rt), '500');
  PERFORM pg_temp.eqt('c4 warehouse kept', (SELECT quantity::text FROM public.inventory_balances WHERE location_id = wLoc AND product_id = pr), '104');
  r := pg_temp.try_sql(format('SELECT public.reconcile_vehicle_route(%L, 100, %L::jsonb, 999, %L)', rt, '[]', tA));
  PERFORM pg_temp.eqt('c4 refused with no returns too', (r LIKE 'This trip is already ended%')::text, 'true');
  ok := ok || 'c4: ending the trip again refused; cash and stock unchanged'::text;

  RAISE EXCEPTION 'ALL OK (rolled back): %', array_to_string(ok, ' | ');
END $t$;
