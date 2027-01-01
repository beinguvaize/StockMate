-- ==============================================================
-- Undo of a return takes back the batch the return minted (20270196)
-- ==============================================================
-- One DO block ending in RAISE EXCEPTION ('ALL OK' with the figures, or
-- 'FAIL ...'), so nothing persists. Builds its own throwaway shop (fresh ids
-- every run: DELETE is a soft delete, so a reused id would silently no-op).
-- Run on DEV:  supabase db query --linked -f supabase/tests/return_undo_retires_batch_test.sql
--
-- One warehouse. Each case has its own product, because every return in this
-- block shares one transaction time.
--   1  no batch (ESTIMATED at costPrice): return 2 of 3 mints a batch of 2,
--      recorded in added_batches; undo retires it (0 left, deleted_at),
--      stock back as after the sale, no open batch left, costPrice unchanged
--   2  LAST_KNOWN, and the effect on the next sale: 1 sold from a purchase
--      batch @12 + 2 at costPrice 10; return all 3 (1 back on the purchase
--      batch, 2 minted @12); a new purchase batch @20 arrives; undo; the
--      minted batch is gone, costPrice re-averages to 20, and the next sale
--      of 2 draws the @20 batch (cost 40) -- before 20270196 it drew the
--      phantom @12 batch (cost 24)
--   3  two lines of one product in one return: two batches, both recorded,
--      both retired
--   4  the minted batch is drawn by a later sale before the undo: taken off
--      what is left (never below 0), kept (a sale drew it), stock right
--   5  a return recorded before 20270196 (added_batches NULL): its batch,
--      proven by reason text + same transaction time + untouched, is retired
--   6  legacy, not proven: (a) batch drawn from -> left; (b) another return
--      with the same time -> left
--   7  a return that put everything back on batches: added_batches '[]',
--      undo retires nothing
--   8  one signature each; grants, SECURITY DEFINER, VOLATILE kept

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

CREATE OR REPLACE FUNCTION pg_temp.bal(p_product text) RETURNS numeric
LANGUAGE sql AS $$ SELECT COALESCE(sum(quantity)::numeric, 0) FROM public.inventory_balances WHERE product_id = p_product $$;

-- open batch units of a product (live batches)
CREATE OR REPLACE FUNCTION pg_temp.open(p_product text) RETURNS numeric
LANGUAGE sql AS $$ SELECT COALESCE(sum(qty_remaining), 0) FROM public.product_batches WHERE product_id = p_product AND deleted_at IS NULL $$;

-- the ADJUSTMENT batches a return of this product minted
CREATE OR REPLACE FUNCTION pg_temp.minted(p_product text) RETURNS TABLE (id uuid, qty_received numeric, qty_remaining numeric, deleted boolean, unit_cost numeric, cost_basis text)
LANGUAGE sql AS $$
  SELECT id, qty_received, qty_remaining, deleted_at IS NOT NULL, unit_cost, cost_basis FROM public.product_batches
   WHERE product_id = p_product AND origin = 'ADJUSTMENT' AND note LIKE 'Sales return:%' ORDER BY created_at, id
$$;

CREATE OR REPLACE FUNCTION pg_temp.ln(p_pid text, p_qty numeric, p_rate numeric DEFAULT 10) RETURNS jsonb
LANGUAGE sql AS $$
  SELECT jsonb_build_object('id', p_pid, 'name', (SELECT name FROM public.products WHERE id = p_pid),
                            'quantity', p_qty, 'rate', p_rate, 'taxRate', 0, 'cess', 0);
$$;

CREATE OR REPLACE FUNCTION pg_temp.sell(p_id text, p_items jsonb, p_total numeric) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  PERFORM public.process_sale(
    p_id => p_id, p_shop_id => current_setting('rb_test.client'), p_items => p_items, p_total_amount => p_total,
    p_payment_method => 'CREDIT', p_payment_status => 'UNPAID', p_paid_amount => 0, p_date => '2026-12-01',
    p_user_id => current_setting('rb_test.user')::uuid, p_tenant_id => current_setting('rb_test.tenant')::uuid);
END $$;

CREATE OR REPLACE FUNCTION pg_temp.ret(p_id text, p_sale text, p_items jsonb, p_amount numeric) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  PERFORM public.process_sales_return(p_id => p_id, p_tenant_id => current_setting('rb_test.tenant')::uuid,
    p_sale_id => p_sale, p_invoice_id => NULL, p_client_id => current_setting('rb_test.client'),
    p_client_name => 'rb client', p_items => p_items, p_total_amount => p_amount, p_reason => 'rb test',
    p_date => DATE '2026-12-05');
END $$;

DO $t$
DECLARE
  tag text := substr(md5(gen_random_uuid()::text), 1, 6);
  t   uuid := gen_random_uuid();  u uuid := gen_random_uuid();  w uuid := gen_random_uuid();
  k text; c text; p text;
  m record; v numeric; b1 uuid; b2 uuid;
  ok  text[] := ARRAY[]::text[];
  sig_r text := 'public.process_sales_return(text,uuid,text,text,text,text,jsonb,numeric,text,date,numeric,text)';
  sig_u text := 'public.reverse_sales_return(text,uuid)';
BEGIN
  k := 'RBT' || tag || '-'; c := k || 'C';
  PERFORM set_config('rb_test.tenant', t::text, true);
  PERFORM set_config('rb_test.user', u::text, true);
  PERFORM set_config('rb_test.client', c, true);
  PERFORM set_config('app.restoring', 'on', true);  -- no Main Warehouse from the sign-up trigger (20270309): the test makes its own places
  INSERT INTO public.tenants (id, name, slug) VALUES (t, 'Return batch test ' || tag, 'rb-test-' || tag);
  PERFORM set_config('app.restoring', '', true);
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (u::text, 'rb owner', t, ARRAY['OWNER']);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', u, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', u::text, true);
  INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance, is_default) VALUES (k || 'CASH', t, 'Cash', 'CASH', 0, true);
  INSERT INTO public.inventory_locations (id, tenant_id, name, type) VALUES (w, t, 'W', 'WAREHOUSE');
  INSERT INTO public.clients (id, tenant_id, name) VALUES (c, t, 'rb client');
  INSERT INTO public.products (id, tenant_id, name, "costPrice", "sellingPrice", "taxRate", tax_rate)
  SELECT k || x, t, 'rb ' || x, 15, 40, 0, 0 FROM unnest(ARRAY['N1','L2','N3','N4','N5','N6A','N6B','B7']) x;
  UPDATE public.products SET "costPrice" = 10 WHERE id = k || 'L2';
  INSERT INTO public.inventory_balances (location_id, product_id, quantity, tenant_id)
  SELECT w, k || x, 20, t FROM unnest(ARRAY['N1','L2','N3','N4','N5','N6A','N6B','B7']) x;
  INSERT INTO public.purchases (id, tenant_id) VALUES (k || 'PUR1', t), (k || 'PUR2', t);
  INSERT INTO public.product_batches (tenant_id, product_id, purchase_id, received_date, unit_cost, qty_received, qty_remaining) VALUES
    (t, k || 'L2', k || 'PUR1', DATE '2026-10-01', 12, 1, 1),
    (t, k || 'B7', NULL, DATE '2026-10-01', 9, 10, 10);

  -- ── 1. ESTIMATED: minted, recorded, retired ──────────────────────────────
  p := k || 'N1';
  PERFORM pg_temp.sell(k || 'S1', jsonb_build_array(pg_temp.ln(p, 3)), 30);
  PERFORM pg_temp.ret(k || 'R1', k || 'S1', jsonb_build_array(pg_temp.ln(p, 2)), 20);
  SELECT * INTO m FROM pg_temp.minted(p) LIMIT 1;
  PERFORM pg_temp.eq('1 minted', (SELECT count(*) FROM pg_temp.minted(p)), 1);
  PERFORM pg_temp.eq('1 minted qty', m.qty_remaining, 2);
  PERFORM pg_temp.eqt('1 minted basis', m.cost_basis, 'ESTIMATED');
  PERFORM pg_temp.eqt('1 recorded', (SELECT added_batches::text FROM public.sales_returns WHERE id = k || 'R1'),
                      jsonb_build_array(jsonb_build_object('batch_id', m.id, 'product_id', p, 'qty', 2))::text);
  PERFORM pg_temp.eq('1 stock after return', pg_temp.bal(p), 19);
  PERFORM public.reverse_sales_return(k || 'R1', t);
  SELECT * INTO m FROM pg_temp.minted(p) LIMIT 1;
  PERFORM pg_temp.eq('1 retired qty', m.qty_remaining, 0);
  PERFORM pg_temp.eqt('1 retired', m.deleted::text, 'true');
  PERFORM pg_temp.eq('1 no open batch', pg_temp.open(p), 0);
  PERFORM pg_temp.eq('1 stock after undo', pg_temp.bal(p), 17);
  PERFORM pg_temp.eq('1 costPrice', (SELECT "costPrice" FROM public.products WHERE id = p), 15);
  ok := ok || '1: no-batch return of 2 minted an ESTIMATED batch of 2 (recorded); undo: batch 0 + retired, stock 19->17, costPrice 15'::text;

  -- ── 2. LAST_KNOWN and the next sale ──────────────────────────────────────
  p := k || 'L2';
  PERFORM pg_temp.sell(k || 'S2', jsonb_build_array(pg_temp.ln(p, 3)), 30);
  PERFORM pg_temp.eq('2 sale cost', (SELECT "totalCogs" FROM public.sales WHERE id = k || 'S2'), 12 + 2 * 10);
  PERFORM pg_temp.ret(k || 'R2', k || 'S2', jsonb_build_array(pg_temp.ln(p, 3)), 30);
  SELECT * INTO m FROM pg_temp.minted(p) LIMIT 1;
  PERFORM pg_temp.eqt('2 minted basis', m.cost_basis, 'LAST_KNOWN');
  PERFORM pg_temp.eq('2 minted cost', m.unit_cost, 12);
  PERFORM pg_temp.eq('2 minted qty', m.qty_remaining, 2);
  INSERT INTO public.product_batches (tenant_id, product_id, purchase_id, received_date, unit_cost, qty_received, qty_remaining)
  VALUES (t, p, k || 'PUR2', CURRENT_DATE + 1, 20, 4, 4);
  PERFORM public.recompute_product_cost(t, p);
  v := (SELECT "costPrice" FROM public.products WHERE id = p);
  PERFORM public.reverse_sales_return(k || 'R2', t);
  SELECT * INTO m FROM pg_temp.minted(p) LIMIT 1;
  PERFORM pg_temp.eqt('2 retired', m.deleted::text || '/' || m.qty_remaining, 'true/0.000');
  PERFORM pg_temp.eq('2 open = the new batch only', pg_temp.open(p), 4);
  PERFORM pg_temp.eq('2 costPrice re-averaged', (SELECT "costPrice" FROM public.products WHERE id = p), 20);
  PERFORM pg_temp.sell(k || 'S2b', jsonb_build_array(pg_temp.ln(p, 2)), 20);
  PERFORM pg_temp.eq('2 next sale draws the real batch', (SELECT "totalCogs" FROM public.sales WHERE id = k || 'S2b'), 40);
  ok := ok || format('2: LAST_KNOWN @12 batch of 2 minted; costPrice with new @20 batch %s; after undo 20; next sale of 2 costs 40 (was 24 off the phantom)', v);

  -- ── 3. two lines of one product ──────────────────────────────────────────
  p := k || 'N3';
  PERFORM pg_temp.sell(k || 'S3', jsonb_build_array(pg_temp.ln(p, 4)), 40);
  PERFORM pg_temp.ret(k || 'R3', k || 'S3', jsonb_build_array(pg_temp.ln(p, 1), pg_temp.ln(p, 2)), 30);
  PERFORM pg_temp.eq('3 two minted', (SELECT count(*) FROM pg_temp.minted(p)), 2);
  PERFORM pg_temp.eq('3 two recorded, distinct', (SELECT count(DISTINCT e->>'batch_id') FROM public.sales_returns r,
                     jsonb_array_elements(r.added_batches) e WHERE r.id = k || 'R3'), 2);
  PERFORM public.reverse_sales_return(k || 'R3', t);
  PERFORM pg_temp.eq('3 both retired', (SELECT count(*) FROM pg_temp.minted(p) WHERE deleted AND qty_remaining = 0), 2);
  PERFORM pg_temp.eq('3 stock', pg_temp.bal(p), 16);
  ok := ok || '3: one return, two lines (1+2) of one product: two batches recorded and retired; stock 16'::text;

  -- ── 4. minted batch drawn before the undo ────────────────────────────────
  p := k || 'N4';
  PERFORM pg_temp.sell(k || 'S4', jsonb_build_array(pg_temp.ln(p, 3)), 30);
  PERFORM pg_temp.ret(k || 'R4', k || 'S4', jsonb_build_array(pg_temp.ln(p, 2)), 20);
  PERFORM pg_temp.sell(k || 'S4b', jsonb_build_array(pg_temp.ln(p, 1)), 10);
  PERFORM pg_temp.eq('4 drawn', (SELECT count(*) FROM public.sale_batch_consumption WHERE sale_id = k || 'S4b'), 1);
  PERFORM public.reverse_sales_return(k || 'R4', t);
  SELECT * INTO m FROM pg_temp.minted(p) LIMIT 1;
  PERFORM pg_temp.eqt('4 emptied, kept', m.deleted::text || '/' || m.qty_remaining, 'false/0.000');
  PERFORM pg_temp.eq('4 stock', pg_temp.bal(p), 16);
  ok := ok || '4: minted 2, a sale drew 1, undo: batch 1 -> 0 (not below), kept since a sale drew it; stock 16'::text;

  -- ── 5. legacy, proven ────────────────────────────────────────────────────
  p := k || 'N5';
  PERFORM pg_temp.sell(k || 'S5', jsonb_build_array(pg_temp.ln(p, 3)), 30);
  PERFORM pg_temp.ret(k || 'R5', k || 'S5', jsonb_build_array(pg_temp.ln(p, 2)), 20);
  b1 := (SELECT id FROM pg_temp.minted(p) LIMIT 1);
  -- as a return recorded before 20270196 in its own transaction
  UPDATE public.sales_returns SET added_batches = NULL, created_at = now() - interval '5 minutes' WHERE id = k || 'R5';
  UPDATE public.product_batches SET created_at = now() - interval '5 minutes' WHERE id = b1;
  PERFORM public.reverse_sales_return(k || 'R5', t);
  SELECT * INTO m FROM pg_temp.minted(p) LIMIT 1;
  PERFORM pg_temp.eqt('5 legacy retired', m.deleted::text || '/' || m.qty_remaining, 'true/0.000');
  PERFORM pg_temp.eq('5 stock', pg_temp.bal(p), 17);
  ok := ok || '5: legacy return (no added_batches), its batch proven (reason, same time, untouched): retired'::text;

  -- ── 6. legacy, not proven ────────────────────────────────────────────────
  p := k || 'N6A';
  PERFORM pg_temp.sell(k || 'S6a', jsonb_build_array(pg_temp.ln(p, 3)), 30);
  PERFORM pg_temp.ret(k || 'R6a', k || 'S6a', jsonb_build_array(pg_temp.ln(p, 2)), 20);
  b1 := (SELECT id FROM pg_temp.minted(p) LIMIT 1);
  UPDATE public.sales_returns SET added_batches = NULL, created_at = now() - interval '7 minutes' WHERE id = k || 'R6a';
  UPDATE public.product_batches SET created_at = now() - interval '7 minutes', qty_remaining = 1 WHERE id = b1;  -- drawn from
  PERFORM public.reverse_sales_return(k || 'R6a', t);
  PERFORM pg_temp.eqt('6a left', (SELECT (deleted_at IS NULL)::text || '/' || qty_remaining FROM public.product_batches WHERE id = b1), 'true/1.000');

  p := k || 'N6B';
  PERFORM pg_temp.sell(k || 'S6b', jsonb_build_array(pg_temp.ln(p, 3)), 30);
  PERFORM pg_temp.ret(k || 'R6b', k || 'S6b', jsonb_build_array(pg_temp.ln(p, 2)), 20);
  b2 := (SELECT id FROM pg_temp.minted(p) LIMIT 1);
  -- R6b shares its transaction time with another standing return (R6c)
  PERFORM pg_temp.sell(k || 'S6c', jsonb_build_array(pg_temp.ln(k || 'B7', 1)), 10);
  PERFORM pg_temp.ret(k || 'R6c', k || 'S6c', jsonb_build_array(pg_temp.ln(k || 'B7', 1)), 10);
  UPDATE public.sales_returns SET added_batches = NULL, created_at = now() - interval '9 minutes' WHERE id IN (k || 'R6b', k || 'R6c');
  UPDATE public.product_batches SET created_at = now() - interval '9 minutes' WHERE id = b2;
  PERFORM public.reverse_sales_return(k || 'R6b', t);
  PERFORM pg_temp.eqt('6b left', (SELECT (deleted_at IS NULL)::text || '/' || qty_remaining FROM public.product_batches WHERE id = b2), 'true/2.000');
  ok := ok || '6: legacy, not proven: (a) batch drawn from -> left at 1; (b) two returns share the time -> left at 2'::text;

  -- ── 7. all back on batches: nothing minted, nothing retired ──────────────
  p := k || 'B7';
  PERFORM pg_temp.sell(k || 'S7', jsonb_build_array(pg_temp.ln(p, 3)), 30);
  PERFORM pg_temp.ret(k || 'R7', k || 'S7', jsonb_build_array(pg_temp.ln(p, 2)), 20);
  PERFORM pg_temp.eqt('7 recorded empty', (SELECT added_batches::text FROM public.sales_returns WHERE id = k || 'R7'), '[]');
  PERFORM public.reverse_sales_return(k || 'R7', t);
  PERFORM pg_temp.eq('7 no minted', (SELECT count(*) FROM pg_temp.minted(p)), 0);
  PERFORM pg_temp.eq('7 batch as after sales', pg_temp.open(p), 10 - 1 - 3 + 1);
  ok := ok || '7: return fully back on batches: added_batches [], undo retires nothing'::text;

  -- ── 8. signatures, grants ────────────────────────────────────────────────
  PERFORM pg_temp.eq('8 one return fn', (SELECT count(*) FROM pg_proc WHERE proname = 'process_sales_return' AND pronamespace = 'public'::regnamespace), 1);
  PERFORM pg_temp.eq('8 one undo fn', (SELECT count(*) FROM pg_proc WHERE proname = 'reverse_sales_return' AND pronamespace = 'public'::regnamespace), 1);
  PERFORM pg_temp.eqt('8 grants', (SELECT string_agg(proacl::text, ',' ORDER BY proname) FROM pg_proc WHERE oid IN (sig_r::regprocedure, sig_u::regprocedure)),
                      '{postgres=X/postgres,authenticated=X/postgres,service_role=X/postgres},{postgres=X/postgres,authenticated=X/postgres,service_role=X/postgres}');
  PERFORM pg_temp.eqt('8 definer/volatile', (SELECT string_agg(prosecdef::text || provolatile::text, ',' ORDER BY proname) FROM pg_proc
                                               WHERE oid IN (sig_r::regprocedure, sig_u::regprocedure)), 'truev,truev');
  ok := ok || '8: one signature each; grants, SECURITY DEFINER, VOLATILE kept'::text;

  RAISE EXCEPTION 'ALL OK: %', array_to_string(ok, ' || ');
END $t$;
