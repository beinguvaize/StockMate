-- ==============================================================
-- bulk_add_products — balance rows, replay, clean refusal
-- ==============================================================
-- Exercises 20261128_b_bulk_add_products.sql. Side-effect-free: everything
-- runs inside one DO block that ends in RAISE EXCEPTION, so it always rolls
-- back. A pass ends with 'ALL OK' in the exception text; a failed check raises
-- 'FAIL: ...' instead.
--
-- Run on DEV only. Set the two ids below to a TEST tenant and one of its users
-- (never FUTURE DISPO or a real shop). The block adds a WAREHOUSE location for
-- the tenant inside the transaction, because adjust_inventory_atomic needs one
-- and some dev tenants have none. Ran green on dev 28 Nov 2026 against
-- 'Aisha Restaurant'.

DO $t$
DECLARE
  t   uuid := 'cfb94548-8198-43e2-8d80-63e9cb36cf39';   -- test tenant
  u   text := 'd8e6dd24-00fe-41a5-997e-ba93115c9366';   -- a user of it
  rows jsonb := '[{"id":"PROD-T-BULK-1","name":"Zz Bulk Test A","sellingPrice":20,"costPrice":12.5,"stock":7,"taxRate":5,"barcode":"ZZBULK0001"},
                  {"id":"PROD-T-BULK-2","name":"Zz Bulk Test B","sellingPrice":9,"costPrice":4,"stock":0}]';
  r jsonb; n int; n2 int; v numeric; c numeric;
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('sub', u, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', u, true);
  INSERT INTO inventory_locations (id, name, type, tenant_id) VALUES (gen_random_uuid(), 'Test warehouse', 'WAREHOUSE', t);

  -- 1. Every product gets a balance row, stock follows it, cost via the batch.
  r := public.bulk_add_products(t, 'REQ-T-1', rows);
  IF NOT (r->>'ok')::boolean OR (r->>'saved')::int <> 2 THEN RAISE EXCEPTION 'FAIL 1 answer: %', r; END IF;
  SELECT count(*) INTO n FROM products p WHERE p.id IN ('PROD-T-BULK-1','PROD-T-BULK-2')
     AND NOT EXISTS (SELECT 1 FROM inventory_balances b WHERE b.product_id = p.id);
  IF n <> 0 THEN RAISE EXCEPTION 'FAIL 1: % products without a balance row', n; END IF;
  SELECT stock, "costPrice" INTO v, c FROM products WHERE id = 'PROD-T-BULK-1';
  IF v <> 7 OR c <> 12.5 THEN RAISE EXCEPTION 'FAIL 1: stock % cost %', v, c; END IF;
  SELECT count(*) INTO n FROM product_batches WHERE product_id = 'PROD-T-BULK-1' AND qty_remaining = 7;
  IF n <> 1 THEN RAISE EXCEPTION 'FAIL 1: % opening batches', n; END IF;

  -- 2. Same request twice = one set of rows.
  SELECT count(*) INTO n FROM movement_log WHERE product_id IN ('PROD-T-BULK-1','PROD-T-BULK-2');
  r := public.bulk_add_products(t, 'REQ-T-1', rows);
  IF NOT (r->>'duplicate')::boolean THEN RAISE EXCEPTION 'FAIL 2: not seen as a replay: %', r; END IF;
  -- A lost answer retried under a NEW request id, same row ids: still one set.
  r := public.bulk_add_products(t, 'REQ-T-2', rows);
  IF (r->>'written')::int <> 0 THEN RAISE EXCEPTION 'FAIL 2: retry wrote % rows', r->>'written'; END IF;
  SELECT count(*) INTO n2 FROM movement_log WHERE product_id IN ('PROD-T-BULK-1','PROD-T-BULK-2');
  SELECT stock INTO v FROM products WHERE id = 'PROD-T-BULK-1';
  IF n2 <> n OR v <> 7 THEN RAISE EXCEPTION 'FAIL 2: movements % -> %, stock %', n, n2, v; END IF;

  -- 3. A bad row refuses cleanly: reasons per row, nothing written, nothing claimed.
  r := public.bulk_add_products(t, 'REQ-T-3', '[
     {"id":"PROD-T-BULK-3","name":"Zz Bulk Test C","sellingPrice":5,"costPrice":2,"stock":3},
     {"id":"PROD-T-BULK-4","name":"zz bulk test a","sellingPrice":5,"costPrice":2},
     {"id":"PROD-T-BULK-5","name":"Zz Bulk Test E","sellingPrice":5,"costPrice":2,"barcode":"ZZBULK0001"},
     {"id":"PROD-T-BULK-6","name":"Zz Bulk Test F","sellingPrice":"abc","costPrice":2}]');
  IF (r->>'ok')::boolean OR (r->>'refused')::int <> 3 THEN RAISE EXCEPTION 'FAIL 3 answer: %', r; END IF;
  IF r->'rows'->0->>'status' <> 'held' THEN RAISE EXCEPTION 'FAIL 3: good row not held: %', r; END IF;
  SELECT count(*) INTO n FROM products WHERE id IN ('PROD-T-BULK-3','PROD-T-BULK-4','PROD-T-BULK-5','PROD-T-BULK-6');
  SELECT count(*) INTO n2 FROM processed_ops WHERE fn = 'bulk_add_products' AND op_id = t::text || ':REQ-T-3';
  IF n <> 0 OR n2 <> 0 THEN RAISE EXCEPTION 'FAIL 3: % products, % claims written', n, n2; END IF;

  -- 4. Another shop's tenant id is refused.
  BEGIN
    r := public.bulk_add_products('00000000-0000-4000-8000-00000000dead', 'REQ-T-4', rows);
    RAISE EXCEPTION 'FAIL 4: wrong tenant accepted';
  EXCEPTION WHEN others THEN
    IF SQLERRM LIKE 'FAIL%' THEN RAISE; END IF;
  END;

  RAISE EXCEPTION 'ALL OK (rolled back)';
END $t$;
