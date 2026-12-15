-- ==============================================================
-- A return puts the goods back where the bill took them from (20270194)
-- ==============================================================
-- One DO block ending in RAISE EXCEPTION ('ALL OK' with the figures, or
-- 'FAIL ...'), so nothing persists. Builds its own throwaway shop (fresh ids
-- every run: DELETE is a soft delete, so a reused id would silently no-op).
-- Run on DEV:  supabase db query --linked -f supabase/tests/return_restocks_bill_location_test.sql
--
-- Shop: W1 (oldest warehouse), W2, W3 (later deleted), VAN (a vehicle).
-- PB has a batch; PN has none (sold at costPrice, its return goes through
-- adjust_inventory_atomic).
--   1  bill at W2, return of a batched line: back to W2, W1 untouched,
--      restock_location_id = W2
--   2  bill at W2, return of a no-batch line: also W2 (was "a" warehouse)
--   3  undo of both: taken from W2 again, W1 untouched, stock as before
--   4  bill whose location is NULL (old bills): the oldest warehouse, W1
--   5  return with no bill: W1
--   6  van bill whose van location is deleted since: W1 (a live van's return
--      goes back on the van from 20270198: return_goes_back_on_the_van_test.sql)
--   7  bill at a warehouse deleted since: W1
--   8  a return recorded before 20270194 (restock_location_id NULL, stock
--      put in W1 as the old code did): undo takes it from W1, as before
--   9  one signature each; grants, SECURITY DEFINER, VOLATILE kept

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

-- balance of a product at a location (0 when no row)
CREATE OR REPLACE FUNCTION pg_temp.bal(p_product text, p_loc uuid) RETURNS numeric
LANGUAGE sql AS $$
  SELECT COALESCE((SELECT quantity::numeric FROM public.inventory_balances WHERE product_id = p_product AND location_id = p_loc), 0)
$$;

CREATE OR REPLACE FUNCTION pg_temp.ln(p_pid text, p_qty numeric, p_rate numeric DEFAULT 10) RETURNS jsonb
LANGUAGE sql AS $$
  SELECT jsonb_build_object('id', p_pid, 'name', (SELECT name FROM public.products WHERE id = p_pid),
                            'quantity', p_qty, 'rate', p_rate, 'taxRate', 0, 'cess', 0);
$$;

CREATE OR REPLACE FUNCTION pg_temp.sell(p_id text, p_items jsonb, p_total numeric, p_loc uuid) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  PERFORM public.process_sale(
    p_id => p_id, p_shop_id => current_setting('rl_test.client'), p_items => p_items, p_total_amount => p_total,
    p_payment_method => 'CREDIT', p_payment_status => 'UNPAID', p_paid_amount => 0, p_date => '2026-12-01',
    p_user_id => current_setting('rl_test.user')::uuid, p_tenant_id => current_setting('rl_test.tenant')::uuid,
    p_location_id => p_loc);
END $$;

CREATE OR REPLACE FUNCTION pg_temp.ret(p_id text, p_sale text, p_items jsonb, p_amount numeric) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  PERFORM public.process_sales_return(p_id => p_id, p_tenant_id => current_setting('rl_test.tenant')::uuid,
    p_sale_id => p_sale, p_invoice_id => NULL, p_client_id => current_setting('rl_test.client'),
    p_client_name => 'rl client', p_items => p_items, p_total_amount => p_amount, p_reason => 'rl test',
    p_date => DATE '2026-12-05');
END $$;

DO $t$
DECLARE
  tag text := substr(md5(gen_random_uuid()::text), 1, 6);
  t   uuid := gen_random_uuid();  u uuid := gen_random_uuid();
  w1  uuid := gen_random_uuid();  w2 uuid := gen_random_uuid();  w3 uuid := gen_random_uuid();
  van uuid := gen_random_uuid();
  k text; c text; pb text; pn text;
  ok  text[] := ARRAY[]::text[];
  sig_r text := 'public.process_sales_return(text,uuid,text,text,text,text,jsonb,numeric,text,date,numeric,text)';
  sig_u text := 'public.reverse_sales_return(text,uuid)';
BEGIN
  k := 'RLT' || tag || '-'; c := k || 'C'; pb := k || 'PB'; pn := k || 'PN';
  PERFORM set_config('rl_test.tenant', t::text, true);
  PERFORM set_config('rl_test.user', u::text, true);
  PERFORM set_config('rl_test.client', c, true);
  INSERT INTO public.tenants (id, name, slug) VALUES (t, 'Return location test ' || tag, 'rl-test-' || tag);
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (u::text, 'rl owner', t, ARRAY['OWNER']);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', u, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', u::text, true);
  INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance, is_default) VALUES (k || 'CASH', t, 'Cash', 'CASH', 0, true);
  INSERT INTO public.inventory_locations (id, tenant_id, name, type, created_at, reference_id) VALUES
    (w1, t, 'W1', 'WAREHOUSE', now() - interval '3 days', NULL),
    (w2, t, 'W2', 'WAREHOUSE', now() - interval '2 days', NULL),
    (w3, t, 'W3', 'WAREHOUSE', now() - interval '1 day', NULL),
    (van, t, 'VAN', 'VEHICLE', now() - interval '4 days', k || 'V1');
  INSERT INTO public.clients (id, tenant_id, name) VALUES (c, t, 'rl client');
  INSERT INTO public.products (id, tenant_id, name, "costPrice", "sellingPrice", "taxRate", tax_rate) VALUES
    (pb, t, 'rl batched', 10, 30, 0, 0), (pn, t, 'rl no batch', 15, 40, 0, 0);
  INSERT INTO public.product_batches (tenant_id, product_id, received_date, unit_cost, qty_received, qty_remaining) VALUES
    (t, pb, DATE '2026-10-01', 10, 100, 100);
  INSERT INTO public.inventory_balances (location_id, product_id, quantity, tenant_id) VALUES
    (w1, pb, 50, t), (w2, pb, 50, t), (w3, pb, 50, t), (van, pb, 50, t),
    (w1, pn, 50, t), (w2, pn, 50, t), (w3, pn, 50, t), (van, pn, 50, t);

  -- ── 1/2. bill at W2: batched and no-batch lines go back to W2 ────────────
  PERFORM pg_temp.sell(k || 'S1', jsonb_build_array(pg_temp.ln(pb, 5), pg_temp.ln(pn, 4)), 90, w2);
  PERFORM pg_temp.eq('1 sold from W2 (PB)', pg_temp.bal(pb, w2), 45);
  PERFORM pg_temp.eq('1 sold from W2 (PN)', pg_temp.bal(pn, w2), 46);
  PERFORM pg_temp.ret(k || 'R1', k || 'S1', jsonb_build_array(pg_temp.ln(pb, 2), pg_temp.ln(pn, 3)), 50);
  PERFORM pg_temp.eq('1 PB back in W2', pg_temp.bal(pb, w2), 47);
  PERFORM pg_temp.eq('1 W1 PB untouched', pg_temp.bal(pb, w1), 50);
  PERFORM pg_temp.eq('1 batch restored', (SELECT jsonb_array_length(batch_restores) FROM public.sales_returns WHERE id = k || 'R1'), 1);
  PERFORM pg_temp.eqt('1 recorded W2', (SELECT restock_location_id::text FROM public.sales_returns WHERE id = k || 'R1'), w2::text);
  PERFORM pg_temp.eq('2 PN back in W2', pg_temp.bal(pn, w2), 49);
  PERFORM pg_temp.eq('2 W1 PN untouched', pg_temp.bal(pn, w1), 50);
  PERFORM pg_temp.eq('2 W3 PN untouched', pg_temp.bal(pn, w3), 50);
  PERFORM pg_temp.eq('2 products.stock PN', (SELECT stock FROM public.products WHERE id = pn), 199);
  ok := ok || '1+2: bill at W2: batched (2) and no-batch (3) lines back in W2; W1/W3 untouched; restock_location_id W2'::text;

  -- ── 3. undo: from W2 again ───────────────────────────────────────────────
  PERFORM public.reverse_sales_return(k || 'R1', t);
  PERFORM pg_temp.eq('3 PB W2 after undo', pg_temp.bal(pb, w2), 45);
  PERFORM pg_temp.eq('3 PN W2 after undo', pg_temp.bal(pn, w2), 46);
  PERFORM pg_temp.eq('3 PB W1 untouched', pg_temp.bal(pb, w1), 50);
  PERFORM pg_temp.eq('3 PN W1 untouched', pg_temp.bal(pn, w1), 50);
  PERFORM pg_temp.eq('3 PN stock', (SELECT stock FROM public.products WHERE id = pn), 196);
  ok := ok || '3: undo takes both lines from W2 again; W1 untouched; stock as after the sale'::text;

  -- ── 4. bill with no location (old bills): oldest warehouse ───────────────
  PERFORM pg_temp.sell(k || 'S4', jsonb_build_array(pg_temp.ln(pb, 3)), 30, w2);
  UPDATE public.sales SET location_id = NULL WHERE id = k || 'S4';
  PERFORM pg_temp.ret(k || 'R4', k || 'S4', jsonb_build_array(pg_temp.ln(pb, 1)), 10);
  PERFORM pg_temp.eq('4 PB W1 +1', pg_temp.bal(pb, w1), 51);
  PERFORM pg_temp.eqt('4 recorded W1', (SELECT restock_location_id::text FROM public.sales_returns WHERE id = k || 'R4'), w1::text);
  PERFORM public.reverse_sales_return(k || 'R4', t);
  PERFORM pg_temp.eq('4 undo W1', pg_temp.bal(pb, w1), 50);
  ok := ok || '4: bill with no location -> W1 (oldest), undo from W1'::text;

  -- ── 5. no bill: oldest warehouse ─────────────────────────────────────────
  PERFORM pg_temp.ret(k || 'R5', NULL, jsonb_build_array(pg_temp.ln(pb, 2)), 20);
  PERFORM pg_temp.eq('5 PB W1 +2', pg_temp.bal(pb, w1), 52);
  PERFORM pg_temp.eqt('5 recorded W1', (SELECT restock_location_id::text FROM public.sales_returns WHERE id = k || 'R5'), w1::text);
  PERFORM public.reverse_sales_return(k || 'R5', t);
  PERFORM pg_temp.eq('5 undo W1', pg_temp.bal(pb, w1), 50);
  ok := ok || '5: return with no bill -> W1, undo from W1'::text;

  -- ── 6. van bill, van location deleted since: oldest warehouse ────────────
  PERFORM pg_temp.sell(k || 'S6', jsonb_build_array(pg_temp.ln(pb, 4)), 40, van);
  PERFORM pg_temp.eq('6 sold from VAN', pg_temp.bal(pb, van), 46);
  UPDATE public.inventory_locations SET deleted_at = now() WHERE id = van;
  PERFORM pg_temp.ret(k || 'R6', k || 'S6', jsonb_build_array(pg_temp.ln(pb, 1)), 10);
  PERFORM pg_temp.eq('6 PB W1 +1', pg_temp.bal(pb, w1), 51);
  PERFORM pg_temp.eq('6 VAN untouched', pg_temp.bal(pb, van), 46);
  PERFORM public.reverse_sales_return(k || 'R6', t);
  PERFORM pg_temp.eq('6 undo W1', pg_temp.bal(pb, w1), 50);
  ok := ok || '6: van bill, van location deleted -> W1 (van untouched), undo from W1'::text;

  -- ── 7. bill at a warehouse deleted since: oldest warehouse ───────────────
  PERFORM pg_temp.sell(k || 'S7', jsonb_build_array(pg_temp.ln(pb, 3)), 30, w3);
  UPDATE public.inventory_locations SET deleted_at = now() WHERE id = w3;
  PERFORM pg_temp.ret(k || 'R7', k || 'S7', jsonb_build_array(pg_temp.ln(pb, 1)), 10);
  PERFORM pg_temp.eq('7 PB W1 +1', pg_temp.bal(pb, w1), 51);
  PERFORM pg_temp.eq('7 W3 untouched', pg_temp.bal(pb, w3), 47);
  PERFORM public.reverse_sales_return(k || 'R7', t);
  PERFORM pg_temp.eq('7 undo W1', pg_temp.bal(pb, w1), 50);
  ok := ok || '7: bill at a deleted warehouse -> W1, undo from W1'::text;

  -- ── 8. a return recorded before 20270194 ─────────────────────────────────
  -- Made now (goes to W2), then turned into what the old code left: no
  -- restock_location_id, the units in W1.
  PERFORM pg_temp.sell(k || 'S8', jsonb_build_array(pg_temp.ln(pb, 3)), 30, w2);
  PERFORM pg_temp.ret(k || 'R8', k || 'S8', jsonb_build_array(pg_temp.ln(pb, 2)), 20);
  UPDATE public.sales_returns SET restock_location_id = NULL WHERE id = k || 'R8';
  UPDATE public.inventory_balances SET quantity = quantity - 2 WHERE product_id = pb AND location_id = w2;
  UPDATE public.inventory_balances SET quantity = quantity + 2 WHERE product_id = pb AND location_id = w1;
  PERFORM pg_temp.eq('8 legacy W1', pg_temp.bal(pb, w1), 52);
  PERFORM pg_temp.eq('8 legacy W2', pg_temp.bal(pb, w2), 39);
  PERFORM public.reverse_sales_return(k || 'R8', t);
  PERFORM pg_temp.eq('8 undo from W1', pg_temp.bal(pb, w1), 50);
  PERFORM pg_temp.eq('8 W2 untouched', pg_temp.bal(pb, w2), 39);
  ok := ok || '8: legacy return (no restock_location_id, units in W1): undo takes them from W1, as before'::text;

  -- ── 9. signatures, grants ────────────────────────────────────────────────
  PERFORM pg_temp.eq('9 one return fn', (SELECT count(*) FROM pg_proc WHERE proname = 'process_sales_return' AND pronamespace = 'public'::regnamespace), 1);
  PERFORM pg_temp.eq('9 one undo fn', (SELECT count(*) FROM pg_proc WHERE proname = 'reverse_sales_return' AND pronamespace = 'public'::regnamespace), 1);
  PERFORM pg_temp.eqt('9 grants r', (SELECT proacl::text FROM pg_proc WHERE oid = sig_r::regprocedure),
                      '{postgres=X/postgres,authenticated=X/postgres,service_role=X/postgres}');
  PERFORM pg_temp.eqt('9 grants u', (SELECT proacl::text FROM pg_proc WHERE oid = sig_u::regprocedure),
                      '{postgres=X/postgres,authenticated=X/postgres,service_role=X/postgres}');
  PERFORM pg_temp.eqt('9 definer/volatile', (SELECT string_agg(prosecdef::text || provolatile::text, ',' ORDER BY proname) FROM pg_proc
                                               WHERE oid IN (sig_r::regprocedure, sig_u::regprocedure)), 'truev,truev');
  ok := ok || '9: one signature each; grants, SECURITY DEFINER, VOLATILE kept'::text;

  RAISE EXCEPTION 'ALL OK: %', array_to_string(ok, ' || ');
END $t$;
