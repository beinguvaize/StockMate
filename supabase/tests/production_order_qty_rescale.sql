-- A build planned at 10 and edited to 4 must consume 4 x BOM on completion.
--
-- DEV ONLY. One DO block that always ends in RAISE EXCEPTION, so everything
-- rolls back. Read "PASS ..." / "FAIL ..." from the error text.
-- Covers: a BOM material in base units (2.5 per unit), a BOM material in the
-- second unit (0.5 box x 12 per box = 6 per unit), and a hand-added material
-- not on the BOM (scaled by 4/10).
DO $t$
DECLARE
  t   uuid := gen_random_uuid();
  wh  uuid := gen_random_uuid();
  b   uuid;
  o   uuid;
  fin text := 'TEST-FIN-' || substr(md5(random()::text), 1, 6);
  r1  text := 'TEST-RAW1-' || substr(md5(random()::text), 1, 6);
  r2  text := 'TEST-RAW2-' || substr(md5(random()::text), 1, 6);
  r3  text := 'TEST-RAW3-' || substr(md5(random()::text), 1, 6);
  res jsonb;
  done jsonb;
  c1 numeric; c2 numeric; c3 numeric; made numeric;
BEGIN
  INSERT INTO public.tenants (id, name, slug) VALUES (t, 'MFG TEST', 'mfg-test-' || substr(t::text, 1, 8));
  INSERT INTO public.inventory_locations (id, tenant_id, name, type) VALUES (wh, t, 'WH', 'WAREHOUSE');
  INSERT INTO public.products (id, tenant_id, name, "costPrice", conversion_factor) VALUES
    (fin, t, 'Finished', 0, NULL), (r1, t, 'Raw base', 2, NULL), (r2, t, 'Raw boxed', 1, 12), (r3, t, 'Raw extra', 1, NULL);
  PERFORM public.adjust_inventory_atomic(r1, wh, 100, 'opening', 'system', t);
  PERFORM public.adjust_inventory_atomic(r2, wh, 100, 'opening', 'system', t);
  PERFORM public.adjust_inventory_atomic(r3, wh, 100, 'opening', 'system', t);

  INSERT INTO public.bom (tenant_id, finished_product_id, name, output_qty) VALUES (t, fin, 'B', 1) RETURNING id INTO b;
  INSERT INTO public.bom_components (tenant_id, bom_id, raw_product_id, quantity, unit) VALUES
    (t, b, r1, 2.5, 'BASE'), (t, b, r2, 0.5, 'SECONDARY');

  -- the draft as the web saves it for 10: BOM x 10, plus 5 of a hand-added material
  INSERT INTO public.production_orders (tenant_id, bom_id, finished_product_id, qty_produced)
       VALUES (t, b, fin, 10) RETURNING id INTO o;
  INSERT INTO public.production_order_materials (tenant_id, production_order_id, raw_product_id, qty_consumed) VALUES
    (t, o, r1, 25), (t, o, r2, 60), (t, o, r3, 5);

  res  := public.set_production_order_qty(o, t, 4);
  done := public.complete_production_order(o, t);

  SELECT 100 - quantity INTO c1 FROM public.inventory_balances WHERE product_id = r1 AND location_id = wh;
  SELECT 100 - quantity INTO c2 FROM public.inventory_balances WHERE product_id = r2 AND location_id = wh;
  SELECT 100 - quantity INTO c3 FROM public.inventory_balances WHERE product_id = r3 AND location_id = wh;
  SELECT quantity INTO made FROM public.inventory_balances WHERE product_id = fin AND location_id = wh;

  RAISE EXCEPTION '% consumed raw1=% (want 10) raw2=% (want 24) extra=% (want 2) made=% (want 4) | set=% | complete=%',
    CASE WHEN c1 = 10 AND c2 = 24 AND c3 = 2 AND made = 4 AND (done->>'success')::boolean THEN 'PASS' ELSE 'FAIL' END,
    c1, c2, c3, made, res, done;
END $t$;
