-- ==============================================================
-- A return of a van bill goes back on the van (20270198)
-- ==============================================================
-- One DO block ending in RAISE EXCEPTION ('ALL OK' with the figures, or
-- 'FAIL ...'), so nothing persists. Builds its own throwaway shop (fresh ids
-- every run: DELETE is a soft delete, so a reused id would silently no-op).
-- Run on DEV:  supabase db query --linked -f supabase/tests/return_goes_back_on_the_van_test.sql
-- With 20270198 undone, case 1 fails (the units go to W1, as before).
--
-- Shop: W1 (oldest warehouse), W2, and six vans, each a VEHICLE location with
-- a vehicles row. PB has a batch; PN has none (its return goes through
-- adjust_inventory_atomic).
--   1  van bill, no route: batched and no-batch lines back on the van;
--      W1 untouched; restock_location_id = the van; the no-batch units are a
--      RETURN in vehicle_stock_movements (was classified SALE)
--   2  undo of 1: taken off the same van; W1 untouched
--   3  van bill on an ACTIVE route: back on the van
--   4  van bill whose route is RECONCILED (trip ended): W1, as before
--   5  van bill, van location deleted since: W1
--   6  van bill, vehicle deleted since: W1
--   7  van bill whose route id matches no route: W1
--   8  warehouse bill (W2): W2, unchanged (20270194)
--   9  one signature; grants, SECURITY DEFINER, VOLATILE kept

CREATE OR REPLACE FUNCTION pg_temp.eq(p_label text, p_got numeric, p_want numeric) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  IF p_got IS DISTINCT FROM p_want THEN RAISE EXCEPTION 'FAIL %: got % want %', p_label, p_got, p_want; END IF;
END $$;

CREATE OR REPLACE FUNCTION pg_temp.eqt(p_label text, p_got text, p_want text) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  IF p_got IS DISTINCT FROM p_want THEN RAISE EXCEPTION 'FAIL %: got [%] want [%]', p_label, p_got, p_want; END IF;
END $$;

CREATE OR REPLACE FUNCTION pg_temp.bal(p_product text, p_loc uuid) RETURNS numeric
LANGUAGE sql AS $$
  SELECT COALESCE((SELECT quantity::numeric FROM public.inventory_balances WHERE product_id = p_product AND location_id = p_loc), 0)
$$;

CREATE OR REPLACE FUNCTION pg_temp.ln(p_pid text, p_qty numeric, p_rate numeric DEFAULT 10) RETURNS jsonb
LANGUAGE sql AS $$
  SELECT jsonb_build_object('id', p_pid, 'name', (SELECT name FROM public.products WHERE id = p_pid),
                            'quantity', p_qty, 'rate', p_rate, 'taxRate', 0, 'cess', 0);
$$;

CREATE OR REPLACE FUNCTION pg_temp.sell(p_id text, p_items jsonb, p_total numeric, p_loc uuid, p_route text DEFAULT NULL) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  PERFORM public.process_sale(
    p_id => p_id, p_shop_id => current_setting('vr_test.client'), p_items => p_items, p_total_amount => p_total,
    p_payment_method => 'CREDIT', p_payment_status => 'UNPAID', p_paid_amount => 0, p_date => '2026-12-01',
    p_user_id => current_setting('vr_test.user')::uuid, p_tenant_id => current_setting('vr_test.tenant')::uuid,
    p_location_id => p_loc, p_route_id => p_route);
END $$;

CREATE OR REPLACE FUNCTION pg_temp.ret(p_id text, p_sale text, p_items jsonb, p_amount numeric) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  PERFORM public.process_sales_return(p_id => p_id, p_tenant_id => current_setting('vr_test.tenant')::uuid,
    p_sale_id => p_sale, p_invoice_id => NULL, p_client_id => current_setting('vr_test.client'),
    p_client_name => 'vr client', p_items => p_items, p_total_amount => p_amount, p_reason => 'vr test',
    p_date => DATE '2026-12-05');
END $$;

DO $t$
DECLARE
  tag text := substr(md5(gen_random_uuid()::text), 1, 6);
  t   uuid := gen_random_uuid();  u uuid := gen_random_uuid();
  w1  uuid := gen_random_uuid();  w2 uuid := gen_random_uuid();
  v   uuid[] := ARRAY[gen_random_uuid(), gen_random_uuid(), gen_random_uuid(),
                      gen_random_uuid(), gen_random_uuid(), gen_random_uuid()];
  k text; c text; pb text; pn text; i int;
  ok  text[] := ARRAY[]::text[];
  sig_r text := 'public.process_sales_return(text,uuid,text,text,text,text,jsonb,numeric,text,date,numeric,text)';
BEGIN
  k := 'VRT' || tag || '-'; c := k || 'C'; pb := k || 'PB'; pn := k || 'PN';
  PERFORM set_config('vr_test.tenant', t::text, true);
  PERFORM set_config('vr_test.user', u::text, true);
  PERFORM set_config('vr_test.client', c, true);
  INSERT INTO public.tenants (id, name, slug) VALUES (t, 'Van return test ' || tag, 'vr-test-' || tag);
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (u::text, 'vr owner', t, ARRAY['OWNER']);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', u, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', u::text, true);
  INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance, is_default) VALUES (k || 'CASH', t, 'Cash', 'CASH', 0, true);
  INSERT INTO public.inventory_locations (id, tenant_id, name, type, created_at) VALUES
    (w1, t, 'W1', 'WAREHOUSE', now() - interval '3 days'),
    (w2, t, 'W2', 'WAREHOUSE', now() - interval '2 days');
  FOR i IN 1 .. 6 LOOP
    -- location first, so the vehicles trigger finds it and adds no second one
    INSERT INTO public.inventory_locations (id, tenant_id, name, type, created_at, reference_id)
         VALUES (v[i], t, 'VAN' || i, 'VEHICLE', now() - interval '4 days', k || 'V' || i);
    INSERT INTO public.vehicles (id, tenant_id, name) VALUES (k || 'V' || i, t, 'Van ' || i);
  END LOOP;
  INSERT INTO public.clients (id, tenant_id, name) VALUES (c, t, 'vr client');
  INSERT INTO public.products (id, tenant_id, name, "costPrice", "sellingPrice", "taxRate", tax_rate) VALUES
    (pb, t, 'vr batched', 10, 30, 0, 0), (pn, t, 'vr no batch', 15, 40, 0, 0);
  INSERT INTO public.product_batches (tenant_id, product_id, received_date, unit_cost, qty_received, qty_remaining) VALUES
    (t, pb, DATE '2026-10-01', 10, 100, 100);
  INSERT INTO public.inventory_balances (location_id, product_id, quantity, tenant_id)
    SELECT l, p, 50, t FROM unnest(ARRAY[w1, w2] || v) l, unnest(ARRAY[pb, pn]) p;
  INSERT INTO public.routes (id, tenant_id, "vehicleId", status, date) VALUES
    (k || 'R-ACTIVE', t, k || 'V2', 'ACTIVE', '2026-12-01'),
    (k || 'R-DONE',   t, k || 'V3', 'RECONCILED', '2026-12-01');

  -- ── 1. van bill, no route: back on the van ──────────────────────────────
  PERFORM pg_temp.sell(k || 'S1', jsonb_build_array(pg_temp.ln(pb, 5), pg_temp.ln(pn, 4)), 90, v[1]);
  PERFORM pg_temp.eq('1 sold from VAN1 (PB)', pg_temp.bal(pb, v[1]), 45);
  PERFORM pg_temp.eq('1 sold from VAN1 (PN)', pg_temp.bal(pn, v[1]), 46);
  PERFORM pg_temp.ret(k || 'X1', k || 'S1', jsonb_build_array(pg_temp.ln(pb, 2), pg_temp.ln(pn, 3)), 50);
  PERFORM pg_temp.eq('1 PB back on VAN1', pg_temp.bal(pb, v[1]), 47);
  PERFORM pg_temp.eq('1 PN back on VAN1', pg_temp.bal(pn, v[1]), 49);
  PERFORM pg_temp.eq('1 W1 PB untouched', pg_temp.bal(pb, w1), 50);
  PERFORM pg_temp.eq('1 W1 PN untouched', pg_temp.bal(pn, w1), 50);
  PERFORM pg_temp.eq('1 batch restored', (SELECT jsonb_array_length(batch_restores) FROM public.sales_returns WHERE id = k || 'X1'), 1);
  PERFORM pg_temp.eqt('1 recorded VAN1', (SELECT restock_location_id::text FROM public.sales_returns WHERE id = k || 'X1'), v[1]::text);
  PERFORM pg_temp.eqt('1 van movement RETURN',
    (SELECT string_agg(movement_type || ':' || trim_scale(qty_delta), ',') FROM public.vehicle_stock_movements
      WHERE tenant_id = t AND vehicle_id = k || 'V1' AND reference_id = k || 'X1'), 'RETURN:3');
  ok := ok || '1: van bill, no route: batched (2) and no-batch (3) back on the van; W1 untouched; recorded; van movement RETURN 3'::text;

  -- ── 2. undo: off the same van ───────────────────────────────────────────
  PERFORM public.reverse_sales_return(k || 'X1', t);
  PERFORM pg_temp.eq('2 PB VAN1 after undo', pg_temp.bal(pb, v[1]), 45);
  PERFORM pg_temp.eq('2 PN VAN1 after undo', pg_temp.bal(pn, v[1]), 46);
  PERFORM pg_temp.eq('2 W1 PB untouched', pg_temp.bal(pb, w1), 50);
  PERFORM pg_temp.eq('2 W1 PN untouched', pg_temp.bal(pn, w1), 50);
  ok := ok || '2: undo takes both lines off the van again; W1 untouched'::text;

  -- ── 3. active route: back on the van ────────────────────────────────────
  PERFORM pg_temp.sell(k || 'S3', jsonb_build_array(pg_temp.ln(pb, 3)), 30, v[2], k || 'R-ACTIVE');
  PERFORM pg_temp.ret(k || 'X3', k || 'S3', jsonb_build_array(pg_temp.ln(pb, 1)), 10);
  PERFORM pg_temp.eq('3 VAN2', pg_temp.bal(pb, v[2]), 48);
  PERFORM pg_temp.eq('3 W1 untouched', pg_temp.bal(pb, w1), 50);
  PERFORM public.reverse_sales_return(k || 'X3', t);
  PERFORM pg_temp.eq('3 undo VAN2', pg_temp.bal(pb, v[2]), 47);
  ok := ok || '3: van bill on an active route -> the van, undo from the van'::text;

  -- ── 4. route reconciled: W1 ─────────────────────────────────────────────
  PERFORM pg_temp.sell(k || 'S4', jsonb_build_array(pg_temp.ln(pb, 3)), 30, v[3], k || 'R-DONE');
  PERFORM pg_temp.ret(k || 'X4', k || 'S4', jsonb_build_array(pg_temp.ln(pb, 1)), 10);
  PERFORM pg_temp.eq('4 W1 +1', pg_temp.bal(pb, w1), 51);
  PERFORM pg_temp.eq('4 VAN3 untouched', pg_temp.bal(pb, v[3]), 47);
  PERFORM pg_temp.eqt('4 recorded W1', (SELECT restock_location_id::text FROM public.sales_returns WHERE id = k || 'X4'), w1::text);
  PERFORM public.reverse_sales_return(k || 'X4', t);
  PERFORM pg_temp.eq('4 undo W1', pg_temp.bal(pb, w1), 50);
  ok := ok || '4: route reconciled -> W1 as before, undo from W1'::text;

  -- ── 5. van location deleted: W1 ─────────────────────────────────────────
  PERFORM pg_temp.sell(k || 'S5', jsonb_build_array(pg_temp.ln(pb, 3)), 30, v[4]);
  UPDATE public.inventory_locations SET deleted_at = now() WHERE id = v[4];
  PERFORM pg_temp.ret(k || 'X5', k || 'S5', jsonb_build_array(pg_temp.ln(pb, 1)), 10);
  PERFORM pg_temp.eq('5 W1 +1', pg_temp.bal(pb, w1), 51);
  PERFORM pg_temp.eq('5 VAN4 untouched', pg_temp.bal(pb, v[4]), 47);
  PERFORM public.reverse_sales_return(k || 'X5', t);
  PERFORM pg_temp.eq('5 undo W1', pg_temp.bal(pb, w1), 50);
  ok := ok || '5: van location deleted -> W1'::text;

  -- ── 6. vehicle deleted: W1 ──────────────────────────────────────────────
  PERFORM pg_temp.sell(k || 'S6', jsonb_build_array(pg_temp.ln(pb, 3)), 30, v[5]);
  UPDATE public.vehicles SET deleted_at = now() WHERE id = k || 'V5' AND tenant_id = t;
  PERFORM pg_temp.ret(k || 'X6', k || 'S6', jsonb_build_array(pg_temp.ln(pb, 1)), 10);
  PERFORM pg_temp.eq('6 W1 +1', pg_temp.bal(pb, w1), 51);
  PERFORM pg_temp.eq('6 VAN5 untouched', pg_temp.bal(pb, v[5]), 47);
  PERFORM public.reverse_sales_return(k || 'X6', t);
  PERFORM pg_temp.eq('6 undo W1', pg_temp.bal(pb, w1), 50);
  ok := ok || '6: vehicle deleted -> W1'::text;

  -- ── 7. route id that matches no route: W1 ───────────────────────────────
  PERFORM pg_temp.sell(k || 'S7', jsonb_build_array(pg_temp.ln(pb, 3)), 30, v[6], k || 'R-NONE');
  PERFORM pg_temp.ret(k || 'X7', k || 'S7', jsonb_build_array(pg_temp.ln(pb, 1)), 10);
  PERFORM pg_temp.eq('7 W1 +1', pg_temp.bal(pb, w1), 51);
  PERFORM pg_temp.eq('7 VAN6 untouched', pg_temp.bal(pb, v[6]), 47);
  PERFORM public.reverse_sales_return(k || 'X7', t);
  PERFORM pg_temp.eq('7 undo W1', pg_temp.bal(pb, w1), 50);
  ok := ok || '7: route not found -> W1'::text;

  -- ── 8. warehouse bill: unchanged ────────────────────────────────────────
  PERFORM pg_temp.sell(k || 'S8', jsonb_build_array(pg_temp.ln(pb, 3), pg_temp.ln(pn, 2)), 50, w2);
  PERFORM pg_temp.ret(k || 'X8', k || 'S8', jsonb_build_array(pg_temp.ln(pb, 1), pg_temp.ln(pn, 1)), 20);
  PERFORM pg_temp.eq('8 W2 PB', pg_temp.bal(pb, w2), 48);
  PERFORM pg_temp.eq('8 W2 PN', pg_temp.bal(pn, w2), 49);
  PERFORM pg_temp.eq('8 W1 untouched', pg_temp.bal(pb, w1), 50);
  PERFORM pg_temp.eqt('8 recorded W2', (SELECT restock_location_id::text FROM public.sales_returns WHERE id = k || 'X8'), w2::text);
  ok := ok || '8: warehouse bill -> its warehouse, unchanged'::text;

  -- ── 9. signature, grants ────────────────────────────────────────────────
  PERFORM pg_temp.eq('9 one return fn', (SELECT count(*) FROM pg_proc WHERE proname = 'process_sales_return' AND pronamespace = 'public'::regnamespace), 1);
  PERFORM pg_temp.eqt('9 grants', (SELECT proacl::text FROM pg_proc WHERE oid = sig_r::regprocedure),
                      '{postgres=X/postgres,authenticated=X/postgres,service_role=X/postgres}');
  PERFORM pg_temp.eqt('9 definer/volatile', (SELECT prosecdef::text || provolatile::text FROM pg_proc WHERE oid = sig_r::regprocedure), 'truev');
  ok := ok || '9: one signature; grants, SECURITY DEFINER, VOLATILE kept'::text;

  RAISE EXCEPTION 'ALL OK: %', array_to_string(ok, ' || ');
END $t$;
