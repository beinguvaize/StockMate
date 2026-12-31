-- ==============================================================
-- 20270221: a cancelled trip is not ended; every return line names its item
-- ==============================================================
--   c5  a CANCELLED route cannot be ended; nothing moves
--   c6  a returned line with no productId is refused with a plain message
--   c8  an unknown route is refused without the tenant id
--   c7  20270218 still holds: a fair return ends the trip once
-- One DO block ending in RAISE EXCEPTION: always rolls back. DEV only.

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

  -- c5
  UPDATE public.routes SET status = 'CANCELLED' WHERE id = rt;
  r := pg_temp.try_sql(format('SELECT public.reconcile_vehicle_route(%L, 100, %L::jsonb, 500, %L)', rt, json_build_array(json_build_object('productId', pr, 'quantity', 1)), tA));
  PERFORM pg_temp.eqt('c5 cancelled refused', (r LIKE 'This trip was cancelled (route %). A cancelled trip cannot be ended.')::text, 'true');
  PERFORM pg_temp.eqt('c5 van unchanged', (SELECT quantity::text FROM public.inventory_balances WHERE location_id = vLoc AND product_id = pr), '10');
  PERFORM pg_temp.eqt('c5 still cancelled', (SELECT status FROM public.routes WHERE id = rt), 'CANCELLED');
  UPDATE public.routes SET status = 'IN_TRANSIT' WHERE id = rt;
  ok := ok || 'c5: a cancelled trip cannot be ended'::text;

  -- c6
  r := pg_temp.try_sql(format('SELECT public.reconcile_vehicle_route(%L, 100, %L::jsonb, 500, %L)', rt,
        json_build_array(json_build_object('productId', pr, 'quantity', 1), json_build_object('quantity', 2)), tA));
  PERFORM pg_temp.eqt('c6 no item refused', r, 'A returned line has no item. Pick the item for every line before ending the trip.');
  r := pg_temp.try_sql(format('SELECT public.reconcile_vehicle_route(%L, 100, %L::jsonb, 500, %L)', rt,
        json_build_array(json_build_object('productId', '  ', 'quantity', 2)), tA));
  PERFORM pg_temp.eqt('c6 blank item refused', r, 'A returned line has no item. Pick the item for every line before ending the trip.');
  PERFORM pg_temp.eqt('c6 route still open', (SELECT status FROM public.routes WHERE id = rt), 'IN_TRANSIT');
  ok := ok || 'c6: a line with no item is refused'::text;

  -- c8
  r := pg_temp.try_sql(format('SELECT public.reconcile_vehicle_route(%L, 100, %L::jsonb, 500, %L)', 'NOPE' || tag, '[]', tA));
  PERFORM pg_temp.eqt('c8 message', r, 'Route NOPE' || tag || ' not found.');
  PERFORM pg_temp.eqt('c8 no tenant id', (position(tA::text in r) = 0)::text, 'true');
  ok := ok || 'c8: unknown route, no tenant id in the message'::text;

  -- c7
  r := pg_temp.try_sql(format('SELECT public.reconcile_vehicle_route(%L, 100, %L::jsonb, 500, %L)', rt, json_build_array(json_build_object('productId', pr, 'quantity', 4)), tA));
  PERFORM pg_temp.eqt('c7 ok', r, NULL);
  r := pg_temp.try_sql(format('SELECT public.reconcile_vehicle_route(%L, 100, %L::jsonb, 500, %L)', rt, '[]', tA));
  PERFORM pg_temp.eqt('c7 once', (r LIKE 'This trip is already ended%')::text, 'true');
  ok := ok || 'c7: a fair return ends the trip once'::text;

  RAISE EXCEPTION 'ALL OK (rolled back): %', array_to_string(ok, ' | ');
END $t$;
