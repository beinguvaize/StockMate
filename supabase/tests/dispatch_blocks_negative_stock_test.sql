-- ==============================================================
-- Dispatch obeys "Stop sale on negative stock" (20270195)
-- ==============================================================
-- One DO block ending in RAISE EXCEPTION ('ALL OK' with the figures, or
-- 'FAIL ...'), so nothing persists. Builds its own throwaway shop (fresh ids
-- every run: DELETE is a soft delete, so a reused id would silently no-op).
-- Run on DEV:  supabase db query --linked -f supabase/tests/dispatch_blocks_negative_stock_test.sql
--
-- Shop with block_negative_stock ON; W1 (oldest, plenty), W2 (short).
-- Bills are saved against W2.
--   1  a counter bill short at W2 is refused by process_sale; the same lines
--      saved as Delivery are accepted (PENDING_DISPATCH), and its dispatch
--      is refused with the SAME message and SQLSTATE (23514)
--   2  the refused dispatch wrote nothing: still PENDING_DISPATCH, no batch
--      taken, no cost, balances and movement log unchanged
--   3  the check is per place: W1 has plenty, W2 is short -> refused
--   4  a SERVICE line is exempt (0 stock, still dispatches)
--   5  block_negative_stock OFF: the short bill dispatches (as before)
--   6  stock topped up at W2: dispatches, costed
--   7  resend of a dispatched bill when stock is short again: quiet no-op
--   8  a voided pending bill: still BILL_IS_VOIDED (checked before stock)
--   9  one signature; grants, SECURITY DEFINER, VOLATILE kept; dispatch_sale's
--      cost loop is still the same as process_sale's (it is a copy of it,
--      20270192: the two must stay in step). Each loop is cut out of the live
--      body between two anchors, comment lines dropped, whitespace collapsed,
--      and the known differences (the variable names) mapped; then the two
--      must be equal. A missing or doubled anchor fails too.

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

-- run a statement; 'OK' or '<SQLSTATE>|<HINT>|<message>'
CREATE OR REPLACE FUNCTION pg_temp.try(p_sql text) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE m text; h text; c text;
BEGIN
  EXECUTE p_sql;
  RETURN 'OK';
EXCEPTION WHEN OTHERS THEN
  GET STACKED DIAGNOSTICS m = MESSAGE_TEXT, h = PG_EXCEPTION_HINT, c = RETURNED_SQLSTATE;
  RETURN c || '|' || COALESCE(h, '') || '|' || m;
END $$;

-- The cost loop of a function body: from 'v_remaining := item.quantity;'
-- through the 'END IF;' that closes 'IF v_remaining > 0 THEN' (the costPrice
-- fallback; nested IFs inside it are counted, so the whole block is taken).
-- Each anchor must occur exactly once. Comments are dropped, whitespace
-- collapsed. NULL when an anchor is missing or doubled, or the block is open.
CREATE OR REPLACE FUNCTION pg_temp.cost_loop(p_src text) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
  a1 text := 'v_remaining := item.quantity;';
  a2 text := 'IF v_remaining > 0 THEN';
  b text; w text; i int; j int; k int; p int; d int;
BEGIN
  IF p_src IS NULL
     OR (length(p_src) - length(replace(p_src, a1, ''))) / length(a1) <> 1
     OR (length(p_src) - length(replace(p_src, a2, ''))) / length(a2) <> 1 THEN
    RETURN NULL;
  END IF;
  i := position(a1 IN p_src);
  j := position(a2 IN p_src);
  IF j < i THEN RETURN NULL; END IF;
  -- Comments out first, so a word in a comment cannot count as an IF.
  b := regexp_replace(substr(p_src, i), '--[^\n]*', '', 'g');
  j := position(a2 IN b);
  IF j = 0 THEN RETURN NULL; END IF;
  -- The END IF that closes this IF: count nested IF / END IF (ELSIF is one
  -- word and does not count), so an IF inside the fallback is taken whole.
  d := 0; p := j;
  LOOP
    k := regexp_instr(b, '\mEND\s+IF\M|\mIF\M', p);
    IF k = 0 THEN RETURN NULL; END IF;
    w := regexp_substr(b, '\mEND\s+IF\M|\mIF\M', p);
    p := k + length(w);
    IF left(w, 3) = 'END' THEN d := d - 1; ELSE d := d + 1; END IF;
    EXIT WHEN d = 0;
  END LOOP;
  IF substr(b, p, 1) = ';' THEN p := p + 1; END IF;
  b := left(b, p - 1);
  RETURN btrim(regexp_replace(b, '\s+', ' ', 'g'));
END $$;

-- dispatch_sale's loop with its known differences mapped to process_sale's
-- names: the bill is v_sale (tenant v_sale.tenant_id, id p_sale_id) where
-- process_sale has v_tenant_id and p_id. Nothing else may differ.
CREATE OR REPLACE FUNCTION pg_temp.cost_loop_dispatch(p_src text) RETURNS text
LANGUAGE sql AS $$
  SELECT replace(replace(pg_temp.cost_loop(p_src), 'v_sale.tenant_id', 'v_tenant_id'), 'p_sale_id', 'p_id')
$$;

CREATE OR REPLACE FUNCTION pg_temp.bal(p_product text, p_loc uuid) RETURNS numeric
LANGUAGE sql AS $$
  SELECT COALESCE((SELECT quantity::numeric FROM public.inventory_balances WHERE product_id = p_product AND location_id = p_loc), 0)
$$;

CREATE OR REPLACE FUNCTION pg_temp.ln(p_pid text, p_qty numeric, p_rate numeric DEFAULT 10) RETURNS jsonb
LANGUAGE sql AS $$
  SELECT jsonb_build_object('id', p_pid, 'name', (SELECT name FROM public.products WHERE id = p_pid),
                            'quantity', p_qty, 'rate', p_rate, 'taxRate', 0, 'cess', 0);
$$;

CREATE OR REPLACE FUNCTION pg_temp.sell_sql(p_id text, p_items jsonb, p_total numeric, p_delivery text) RETURNS text
LANGUAGE sql AS $$
  SELECT format('SELECT public.process_sale(p_id => %L, p_shop_id => %L, p_items => %L::jsonb, p_total_amount => %s,
                   p_payment_method => ''CREDIT'', p_payment_status => ''UNPAID'', p_paid_amount => 0, p_date => ''2026-12-01'',
                   p_user_id => %L::uuid, p_tenant_id => %L::uuid, p_location_id => %L::uuid, p_delivery_method => %L)',
                p_id, current_setting('ns_test.client'), p_items::text, p_total, current_setting('ns_test.user'),
                current_setting('ns_test.tenant'), current_setting('ns_test.w2'), p_delivery);
$$;

DO $t$
DECLARE
  tag text := substr(md5(gen_random_uuid()::text), 1, 6);
  t   uuid := gen_random_uuid();  u uuid := gen_random_uuid();
  w1  uuid := gen_random_uuid();  w2 uuid := gen_random_uuid();
  k text; c text; pa text; pb text; ps text;
  loop_ps text; loop_ds text;
  s text; s_counter text; n_move int;
  ok  text[] := ARRAY[]::text[];
  sig text := 'public.dispatch_sale(text,uuid)';
BEGIN
  k := 'NST' || tag || '-'; c := k || 'C'; pa := k || 'PA'; pb := k || 'PB'; ps := k || 'PS';
  PERFORM set_config('ns_test.tenant', t::text, true);
  PERFORM set_config('ns_test.user', u::text, true);
  PERFORM set_config('ns_test.client', c, true);
  PERFORM set_config('ns_test.w2', w2::text, true);
  INSERT INTO public.tenants (id, name, slug) VALUES (t, 'Dispatch stock test ' || tag, 'ns-test-' || tag);
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (u::text, 'ns owner', t, ARRAY['OWNER']);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', u, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', u::text, true);
  INSERT INTO public.business_profile (id, tenant_id, name, block_negative_stock) VALUES (k || 'BP', t, 'ns shop', true);
  INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance, is_default) VALUES (k || 'CASH', t, 'Cash', 'CASH', 0, true);
  INSERT INTO public.inventory_locations (id, tenant_id, name, type, created_at) VALUES
    (w1, t, 'W1', 'WAREHOUSE', now() - interval '2 days'), (w2, t, 'W2', 'WAREHOUSE', now() - interval '1 day');
  INSERT INTO public.clients (id, tenant_id, name) VALUES (c, t, 'ns client');
  INSERT INTO public.products (id, tenant_id, name, "costPrice", "sellingPrice", "taxRate", tax_rate, product_type) VALUES
    (pa, t, 'ns apple', 10, 30, 0, 0, 'GOODS'), (pb, t, 'ns bread', 20, 50, 0, 0, 'GOODS'),
    (ps, t, 'ns service', 0, 100, 0, 0, 'SERVICE');
  INSERT INTO public.product_batches (tenant_id, product_id, received_date, unit_cost, qty_received, qty_remaining) VALUES
    (t, pa, DATE '2026-10-01', 8, 100, 100), (t, pb, DATE '2026-10-01', 18, 100, 100);
  INSERT INTO public.inventory_balances (location_id, product_id, quantity, tenant_id) VALUES
    (w1, pa, 100, t), (w1, pb, 100, t), (w2, pa, 3, t), (w2, pb, 10, t);

  -- ── 1. counter refused; delivery accepted, its dispatch refused alike ────
  s_counter := pg_temp.try(pg_temp.sell_sql(k || 'F1', jsonb_build_array(pg_temp.ln(pb, 2), pg_temp.ln(pa, 5)), 70, 'PICKUP'));
  PERFORM pg_temp.eqt('1 counter refused', s_counter, '23514||NEGATIVE_STOCK_BLOCKED: ns apple has 3.00 in stock and this bill needs 5.00');
  PERFORM pg_temp.eqt('1 delivery saved', pg_temp.try(pg_temp.sell_sql(k || 'D1', jsonb_build_array(pg_temp.ln(pb, 2), pg_temp.ln(pa, 5)), 70, 'DELIVERY')), 'OK');
  PERFORM pg_temp.eqt('1 pending', (SELECT fulfillment_status FROM public.sales WHERE id = k || 'D1'), 'PENDING_DISPATCH');
  n_move := (SELECT count(*) FROM public.movement_log WHERE tenant_id = t);
  s := pg_temp.try(format('SELECT public.dispatch_sale(%L, %L::uuid)', k || 'D1', u));
  PERFORM pg_temp.eqt('1 dispatch refused like the counter', s, s_counter);
  ok := ok || format('1: counter and dispatch refused alike [%s]', s);

  -- ── 2. nothing written ───────────────────────────────────────────────────
  PERFORM pg_temp.eqt('2 still pending', (SELECT fulfillment_status FROM public.sales WHERE id = k || 'D1'), 'PENDING_DISPATCH');
  PERFORM pg_temp.eq('2 no consumption', (SELECT count(*) FROM public.sale_batch_consumption WHERE sale_id = k || 'D1'), 0);
  PERFORM pg_temp.eq('2 no cost', (SELECT COALESCE("totalCogs", 0) FROM public.sales WHERE id = k || 'D1'), 0);
  PERFORM pg_temp.eq('2 W2 apple', pg_temp.bal(pa, w2), 3);
  PERFORM pg_temp.eq('2 W2 bread', pg_temp.bal(pb, w2), 10);
  PERFORM pg_temp.eq('2 batches', (SELECT sum(qty_remaining) FROM public.product_batches WHERE tenant_id = t), 200);
  PERFORM pg_temp.eq('2 movement', (SELECT count(*) FROM public.movement_log WHERE tenant_id = t), n_move);
  ok := ok || '2: refused dispatch wrote nothing (status, batches, cost, balances, movement log)'::text;

  -- ── 3. per place: W1 has 100 apples, W2 has 3 (checked above) ────────────
  PERFORM pg_temp.eq('3 W1 has plenty', pg_temp.bal(pa, w1), 100);
  ok := ok || '3: W1 holds 100 but the bill is at W2 (3): refused'::text;

  -- ── 4. a service line is exempt ──────────────────────────────────────────
  PERFORM pg_temp.eqt('4 saved', pg_temp.try(pg_temp.sell_sql(k || 'D4', jsonb_build_array(pg_temp.ln(ps, 1, 100), pg_temp.ln(pb, 1, 50)), 150, 'DELIVERY')), 'OK');
  PERFORM pg_temp.eqt('4 dispatched', pg_temp.try(format('SELECT public.dispatch_sale(%L, %L::uuid)', k || 'D4', u)), 'OK');
  PERFORM pg_temp.eq('4 W2 bread', pg_temp.bal(pb, w2), 9);
  ok := ok || '4: service line (no stock) + 1 bread: dispatched'::text;

  -- ── 5. setting off: dispatches as before ─────────────────────────────────
  PERFORM pg_temp.eqt('5 saved', pg_temp.try(pg_temp.sell_sql(k || 'D5', jsonb_build_array(pg_temp.ln(pa, 4)), 40, 'DELIVERY')), 'OK');
  UPDATE public.business_profile SET block_negative_stock = false WHERE tenant_id = t;
  PERFORM pg_temp.eqt('5 dispatched', pg_temp.try(format('SELECT public.dispatch_sale(%L, %L::uuid)', k || 'D5', u)), 'OK');
  PERFORM pg_temp.eq('5 W2 apple floors at 0', pg_temp.bal(pa, w2), 0);
  UPDATE public.business_profile SET block_negative_stock = true WHERE tenant_id = t;
  ok := ok || '5: setting off: 4 apples against 3 dispatched (balance floors at 0, as before)'::text;

  -- ── 6. topped up: dispatches, costed ─────────────────────────────────────
  UPDATE public.inventory_balances SET quantity = 6 WHERE product_id = pa AND location_id = w2;
  PERFORM pg_temp.eqt('6 dispatched', pg_temp.try(format('SELECT public.dispatch_sale(%L, %L::uuid)', k || 'D1', u)), 'OK');
  PERFORM pg_temp.eqt('6 status', (SELECT fulfillment_status FROM public.sales WHERE id = k || 'D1'), 'DISPATCHED');
  PERFORM pg_temp.eq('6 cost', (SELECT "totalCogs" FROM public.sales WHERE id = k || 'D1'), 5 * 8 + 2 * 18);
  PERFORM pg_temp.eq('6 W2 apple', pg_temp.bal(pa, w2), 1);
  ok := ok || format('6: W2 topped up to 6: dispatched, totalCogs %s', (SELECT "totalCogs" FROM public.sales WHERE id = k || 'D1'));

  -- ── 7. resend when short again: quiet no-op ──────────────────────────────
  PERFORM pg_temp.eqt('7 resend', pg_temp.try(format('SELECT public.dispatch_sale(%L, %L::uuid)', k || 'D1', u)), 'OK');
  PERFORM pg_temp.eq('7 W2 apple unchanged', pg_temp.bal(pa, w2), 1);
  ok := ok || '7: resend of the dispatched bill with 1 apple left: OK, nothing moved'::text;

  -- ── 8. voided pending bill: BILL_IS_VOIDED first ─────────────────────────
  PERFORM pg_temp.eqt('8 saved', pg_temp.try(pg_temp.sell_sql(k || 'D8', jsonb_build_array(pg_temp.ln(pa, 50)), 500, 'DELIVERY')), 'OK');
  PERFORM public.void_sale(k || 'D8', 'ns', u);
  s := pg_temp.try(format('SELECT public.dispatch_sale(%L, %L::uuid)', k || 'D8', u));
  PERFORM pg_temp.eqt('8 voided', split_part(s, '|', 2), 'BILL_IS_VOIDED');
  ok := ok || '8: voided short bill: BILL_IS_VOIDED (not the stock message)'::text;

  -- ── 9. signature, grants, cost loop in step with process_sale ──────────
  PERFORM pg_temp.eq('9 one dispatch_sale', (SELECT count(*) FROM pg_proc WHERE proname = 'dispatch_sale' AND pronamespace = 'public'::regnamespace), 1);
  PERFORM pg_temp.eqt('9 grants', (SELECT proacl::text FROM pg_proc WHERE oid = sig::regprocedure),
                      '{postgres=X/postgres,authenticated=X/postgres,service_role=X/postgres}');
  PERFORM pg_temp.eqt('9 definer/volatile', (SELECT prosecdef::text || provolatile::text FROM pg_proc WHERE oid = sig::regprocedure), 'truev');
  SELECT pg_temp.cost_loop(prosrc) INTO loop_ps FROM pg_proc WHERE proname = 'process_sale' AND pronamespace = 'public'::regnamespace;
  SELECT pg_temp.cost_loop_dispatch(prosrc) INTO loop_ds FROM pg_proc WHERE oid = sig::regprocedure;
  IF loop_ps IS NULL THEN RAISE EXCEPTION 'FAIL 9 cost loop: anchors not found once in process_sale'; END IF;
  IF loop_ds IS NULL THEN RAISE EXCEPTION 'FAIL 9 cost loop: anchors not found once in dispatch_sale'; END IF;
  PERFORM pg_temp.eqt('9 dispatch_sale cost loop = process_sale cost loop', loop_ds, loop_ps);
  ok := ok || format('9: one signature; grants, SECURITY DEFINER, VOLATILE kept; cost loops in step (%s chars)', length(loop_ps));

  RAISE EXCEPTION 'ALL OK: %', array_to_string(ok, ' || ');
END $t$;
