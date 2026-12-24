-- ==============================================================
-- Delivery bills: dispatch costs the bill; no return before dispatch
-- (20270192, 20270193)
-- ==============================================================
-- One DO block ending in RAISE EXCEPTION ('ALL OK' with the figures, or
-- 'FAIL ...'), so nothing persists. Builds its own throwaway shop (fresh ids
-- every run: DELETE is a soft delete, so a reused id would silently no-op).
-- Run on DEV:  supabase db query --linked -f supabase/tests/delivery_dispatch_test.sql
--
-- Twin bills: F is a counter bill (FULFILLED), D the same bill saved as
-- Delivery and then dispatched. Each has its own twin products (A1/A2,
-- B1/B2, C1/C2) with identical batches, balances and cost prices, so after
-- every step the two must read the same (product suffix stripped):
--   1  D saved: nothing taken (no batch, no stock, no cost, no COGS lines)
--   2  D dispatched: batches, totalCogs, stock (at the bill's location W2,
--      not the oldest warehouse W1), costPrice and GL lines equal F's.
--      A: two batches, expiry order beats received order; B: 2 batched +
--      1 at costPrice; C: no batch, all at costPrice
--   3  dispatch resend: quiet no-op, nothing more written
--   4  part return on both: batches put back the same way, same line cost
--   5  void both: batches and stock back the same way
--   6  unvoid both: taken again, same cost
--   7  edit both (a fresh twin pair): same batches and cost
--   8  return before dispatch refused, exact words, nothing written
--   9  a return recorded before 20270193 (legacy): its resend is still a
--      quiet no-op (check is after the replay guard), and dispatch then
--      takes and costs every unit on the bill
--  10  pending bill voided: no stock back; dispatch refused (BILL_IS_VOIDED);
--      unvoid takes no stock; then it dispatches normally
--  11  pending bill edited: nothing moves; dispatch takes the edited lines
--  12  signatures, grants, SECURITY DEFINER; process_sale's cost loop
--      still the one dispatch copies (structural, no md5 pin)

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

CREATE OR REPLACE FUNCTION pg_temp.eq(p_label text, p_got numeric, p_want numeric) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  IF p_got IS DISTINCT FROM p_want THEN RAISE EXCEPTION 'FAIL %: got % want %', p_label, p_got, p_want; END IF;
END $$;

-- inventory_balances.quantity is double precision
CREATE OR REPLACE FUNCTION pg_temp.eq(p_label text, p_got double precision, p_want numeric) RETURNS void
LANGUAGE sql AS $$ SELECT pg_temp.eq(p_label, p_got::numeric, p_want) $$;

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

-- one line {"id","name","quantity","rate"}
CREATE OR REPLACE FUNCTION pg_temp.ln(p_pid text, p_qty numeric, p_rate numeric DEFAULT 30) RETURNS jsonb
LANGUAGE sql AS $$
  SELECT jsonb_build_object('id', p_pid, 'name', (SELECT name FROM public.products WHERE id = p_pid),
                            'quantity', p_qty, 'rate', p_rate, 'taxRate', 0, 'cess', 0);
$$;

-- Everything a bill touched, read so that its twin reads the same:
-- product ids lose their twin digit (A1 -> A), dates of stock movements are
-- left out (a dispatch moves stock on its own day).
CREATE OR REPLACE FUNCTION pg_temp.billfp(p_sale text, p_twin text) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
  k  text := current_setting('dd_test.k');
  t  uuid := current_setting('dd_test.tenant')::uuid;
  w1 uuid := current_setting('dd_test.w1')::uuid;
  fp text := ''; part text;
BEGIN
  SELECT format('%s|%s|%s|%s', "totalCogs"::numeric(14,4), "totalAmount", "paymentStatus", voided_at IS NULL)
    INTO part FROM public.sales WHERE id = p_sale AND tenant_id = t;
  fp := fp || 'SALE ' || part;
  SELECT string_agg(format('%s|%s|%s|%s', left(replace(c.product_id, k, ''), 1), b.received_date, c.qty_taken::numeric(14,4), c.unit_cost::numeric(14,4)), ';'
                    ORDER BY c.product_id, b.received_date, c.qty_taken)
    INTO part FROM public.sale_batch_consumption c JOIN public.product_batches b ON b.id = c.batch_id
   WHERE c.sale_id = p_sale AND c.tenant_id = t;
  fp := fp || E'\nCONS ' || COALESCE(part, '');
  SELECT string_agg(format('%s|%s|%s|%s|%s', left(replace(b.product_id, k, ''), 1), b.received_date, b.unit_cost, b.qty_received, b.qty_remaining), ';'
                    ORDER BY b.product_id, b.received_date, b.unit_cost)
    INTO part FROM public.product_batches b
   WHERE b.tenant_id = t AND b.product_id LIKE k || '_' || p_twin;
  fp := fp || E'\nBATCH ' || COALESCE(part, '');
  SELECT string_agg(format('%s|%s|%s', CASE WHEN ib.location_id = w1 THEN 'W1' ELSE 'W2' END, left(replace(ib.product_id, k, ''), 1), ib.quantity), ';'
                    ORDER BY ib.location_id = w1, ib.product_id)
    INTO part FROM public.inventory_balances ib
   WHERE ib.tenant_id = t AND ib.product_id LIKE k || '_' || p_twin;
  fp := fp || E'\nBAL ' || COALESCE(part, '');
  SELECT string_agg(format('%s|%s|%s', left(replace(p.id, k, ''), 1), p.stock, p."costPrice"), ';' ORDER BY p.id)
    INTO part FROM public.products p WHERE p.tenant_id = t AND p.id LIKE k || '_' || p_twin;
  fp := fp || E'\nPROD ' || COALESCE(part, '');
  -- movement: type and quantity only (reasons and days differ by design)
  SELECT string_agg(format('%s|%s|%s', left(replace(m.product_id, k, ''), 1), m.type, m.quantity::numeric(14,4)), ';'
                    ORDER BY m.product_id, m.type, m.quantity)
    INTO part FROM public.movement_log m
   WHERE m.tenant_id = t AND m.product_id LIKE k || '_' || p_twin
     AND m.reason NOT LIKE 'Adjustment%';
  fp := fp || E'\nMOVE ' || COALESCE(part, '');
  SELECT string_agg(format('%s|%s|%s', jsonb_array_length(COALESCE(r.batch_restores, '[]')), r.cost_reversed,
                           (SELECT string_agg(ri.cost_price::numeric(14,4)::text, ',' ORDER BY ri.line_no)
                              FROM public.sales_return_items ri WHERE ri.return_id = r.id AND ri.deleted_at IS NULL)), ';' ORDER BY r.id)
    INTO part FROM public.sales_returns r WHERE r.sale_id = p_sale AND r.tenant_id = t;
  fp := fp || E'\nRET ' || COALESCE(part, '');
  SELECT string_agg(format('%s|%s|%s|%s|%s', j.reference_type, j.date::date, a.code, l.debit, l.credit), ';'
                    ORDER BY j.reference_type, a.code, l.debit, l.credit)
    INTO part FROM public.gl_journals j JOIN public.gl_lines l ON l.journal_id = j.id JOIN public.gl_accounts a ON a.id = l.account_id
   WHERE j.tenant_id = t
     AND (j.reference_id = p_sale
          OR j.reference_id IN (SELECT r.id FROM public.sales_returns r WHERE r.sale_id = p_sale AND r.tenant_id = t));
  fp := fp || E'\nGL ' || COALESCE(part, '');
  RETURN fp;
END $$;

CREATE OR REPLACE FUNCTION pg_temp.sell(p_id text, p_client text, p_items jsonb, p_total numeric, p_delivery text) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  PERFORM public.process_sale(
    p_id => p_id, p_shop_id => p_client, p_items => p_items, p_total_amount => p_total,
    p_payment_method => 'CREDIT', p_payment_status => 'UNPAID', p_paid_amount => 0,
    p_date => '2026-12-01',
    p_user_id => current_setting('dd_test.user')::uuid,
    p_tenant_id => current_setting('dd_test.tenant')::uuid,
    p_location_id => current_setting('dd_test.w2')::uuid,
    p_delivery_method => p_delivery);
END $$;

CREATE OR REPLACE FUNCTION pg_temp.ret_sql(p_id text, p_sale text, p_client text, p_items jsonb, p_amount numeric) RETURNS text
LANGUAGE sql AS $$
  SELECT format('SELECT public.process_sales_return(p_id => %L, p_tenant_id => %L::uuid, p_sale_id => %L, p_invoice_id => NULL,
                   p_client_id => %L, p_client_name => ''dd client'', p_items => %L::jsonb, p_total_amount => %s, p_reason => ''dd test'',
                   p_date => DATE ''2026-12-05'')',
                p_id, current_setting('dd_test.tenant'), p_sale, p_client, p_items::text, p_amount);
$$;

DO $t$
DECLARE
  tag text := substr(md5(gen_random_uuid()::text), 1, 6);
  t   uuid := gen_random_uuid();  u uuid := gen_random_uuid();
  w1  uuid := gen_random_uuid();  w2 uuid := gen_random_uuid();
  k   text; c text;
  s   text; f1 text; d1 text; n1 int; n2 int; n3 int; n4 int; v1 numeric; v2 numeric;
  ok  text[] := ARRAY[]::text[];
  tw  text;
BEGIN
  k := 'DDT' || tag || '-'; c := k || 'C';
  PERFORM set_config('dd_test.k', k, true);
  PERFORM set_config('dd_test.tenant', t::text, true);
  PERFORM set_config('dd_test.user', u::text, true);
  PERFORM set_config('dd_test.w1', w1::text, true);
  PERFORM set_config('dd_test.w2', w2::text, true);
  INSERT INTO public.tenants (id, name, slug) VALUES (t, 'Delivery dispatch test ' || tag, 'dd-test-' || tag);
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (u::text, 'dd owner', t, ARRAY['OWNER']);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', u, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', u::text, true);
  INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance, is_default) VALUES (k || 'CASH', t, 'Cash', 'CASH', 0, true);
  -- W1 is the oldest warehouse (the old dispatch's source); bills are saved against W2.
  INSERT INTO public.inventory_locations (id, tenant_id, name, type, created_at) VALUES
    (w1, t, 'W1', 'WAREHOUSE', now() - interval '2 days'), (w2, t, 'W2', 'WAREHOUSE', now() - interval '1 day');
  INSERT INTO public.clients (id, tenant_id, name) VALUES (c, t, 'dd client');
  FOREACH tw IN ARRAY ARRAY['1', '2', '3', '4'] LOOP
    INSERT INTO public.products (id, tenant_id, name, "costPrice", "sellingPrice", "taxRate", tax_rate) VALUES
      (k || 'A' || tw, t, 'dd A' || tw, 10, 30, 0, 0),
      (k || 'B' || tw, t, 'dd B' || tw, 20, 50, 0, 0),
      (k || 'C' || tw, t, 'dd C' || tw, 15, 40, 0, 0),
      (k || 'E' || tw, t, 'dd E' || tw, 25, 60, 0, 0);
    -- A: the later-received batch expires first, so expiry order wins.
    INSERT INTO public.product_batches (tenant_id, product_id, received_date, expiry_date, unit_cost, qty_received, qty_remaining) VALUES
      (t, k || 'A' || tw, DATE '2026-10-01', DATE '2027-06-01', 8, 5, 5),
      (t, k || 'A' || tw, DATE '2026-10-05', DATE '2027-01-01', 12, 5, 5),
      (t, k || 'B' || tw, DATE '2026-10-02', NULL, 20, 2, 2),
      (t, k || 'E' || tw, DATE '2026-10-03', NULL, 22, 10, 10);
    INSERT INTO public.inventory_balances (location_id, product_id, quantity, tenant_id) VALUES
      (w1, k || 'A' || tw, 10, t), (w1, k || 'B' || tw, 4, t), (w1, k || 'C' || tw, 6, t), (w1, k || 'E' || tw, 10, t),
      (w2, k || 'A' || tw, 10, t), (w2, k || 'B' || tw, 4, t), (w2, k || 'C' || tw, 6, t), (w2, k || 'E' || tw, 10, t);
  END LOOP;

  -- ── 1. F counter bill; D delivery bill, not dispatched ───────────────────
  PERFORM pg_temp.sell(k || 'F', c, jsonb_build_array(pg_temp.ln(k || 'A1', 7), pg_temp.ln(k || 'B1', 3, 50), pg_temp.ln(k || 'C1', 2, 40)), 440, 'PICKUP');
  PERFORM pg_temp.sell(k || 'D', c, jsonb_build_array(pg_temp.ln(k || 'A2', 7), pg_temp.ln(k || 'B2', 3, 50), pg_temp.ln(k || 'C2', 2, 40)), 440, 'DELIVERY');
  PERFORM pg_temp.eqt('1 status', (SELECT fulfillment_status FROM public.sales WHERE id = k || 'D'), 'PENDING_DISPATCH');
  PERFORM pg_temp.eq('1 no consumption', (SELECT count(*) FROM public.sale_batch_consumption WHERE sale_id = k || 'D'), 0);
  PERFORM pg_temp.eq('1 no cost yet', (SELECT COALESCE("totalCogs", 0) FROM public.sales WHERE id = k || 'D'), 0);
  PERFORM pg_temp.eq('1 W2 untouched', (SELECT quantity FROM public.inventory_balances WHERE product_id = k || 'A2' AND location_id = w2), 10);
  PERFORM pg_temp.eq('1 no COGS line', (SELECT count(*) FROM public.gl_journals j JOIN public.gl_lines l ON l.journal_id = j.id
                                           JOIN public.gl_accounts a ON a.id = l.account_id
                                          WHERE j.reference_id = k || 'D' AND a.code IN ('5000', '1200')), 0);
  ok := ok || '1: delivery bill saved: no batch, no stock, no cost, no COGS lines'::text;

  -- ── 2. dispatch D: equal to F ────────────────────────────────────────────
  PERFORM public.dispatch_sale(k || 'D', u);
  PERFORM pg_temp.eqt('2 status', (SELECT fulfillment_status FROM public.sales WHERE id = k || 'D'), 'DISPATCHED');
  PERFORM pg_temp.eq('2 F cost', (SELECT "totalCogs" FROM public.sales WHERE id = k || 'F'), 166);
  PERFORM pg_temp.eq('2 D cost', (SELECT "totalCogs" FROM public.sales WHERE id = k || 'D'), 166);
  PERFORM pg_temp.eq('2 W2 A2', (SELECT quantity FROM public.inventory_balances WHERE product_id = k || 'A2' AND location_id = w2), 3);
  PERFORM pg_temp.eq('2 W1 A2 untouched', (SELECT quantity FROM public.inventory_balances WHERE product_id = k || 'A2' AND location_id = w1), 10);
  PERFORM pg_temp.eq('2 costPrice not written', (SELECT "costPrice" FROM public.products WHERE id = k || 'A2'), 10);
  f1 := pg_temp.billfp(k || 'F', '1'); d1 := pg_temp.billfp(k || 'D', '2');
  PERFORM pg_temp.eqt('2 D equals F', d1, f1);
  PERFORM pg_temp.eq('2 COGS lines', (SELECT sum(l.debit) FROM public.gl_journals j JOIN public.gl_lines l ON l.journal_id = j.id
                                         JOIN public.gl_accounts a ON a.id = l.account_id
                                        WHERE j.reference_id = k || 'D' AND a.code = '5000'), 166);
  PERFORM pg_temp.eq('2 one sale journal', (SELECT count(*) FROM public.gl_journals WHERE reference_id = k || 'D' AND reference_type = 'SALE'), 1);
  ok := ok || format('2: dispatched: totalCogs 166 = counter twin (A 12x5+8x2, B 20x2+20x1 costPrice, C 15x2), W2 A 10->3, W1 untouched, GL 5000 Dr/1200 Cr 166 on %s',
                     (SELECT date::date FROM public.gl_journals WHERE reference_id = k || 'D' AND reference_type = 'SALE'));

  -- ── 3. resend: no-op ─────────────────────────────────────────────────────
  n1 := (SELECT count(*) FROM public.sale_batch_consumption WHERE sale_id = k || 'D');
  n2 := (SELECT count(*) FROM public.movement_log WHERE tenant_id = t);
  PERFORM pg_temp.eqt('3 resend', pg_temp.try(format('SELECT public.dispatch_sale(%L, %L::uuid)', k || 'D', u)), 'OK');
  PERFORM pg_temp.eq('3 consumption', (SELECT count(*) FROM public.sale_batch_consumption WHERE sale_id = k || 'D'), n1);
  PERFORM pg_temp.eq('3 movement', (SELECT count(*) FROM public.movement_log WHERE tenant_id = t), n2);
  PERFORM pg_temp.eqt('3 still equal', pg_temp.billfp(k || 'D', '2'), f1);
  ok := ok || '3: dispatch resend -> OK, nothing written'::text;

  -- ── 4. part return on both ───────────────────────────────────────────────
  PERFORM pg_temp.eqt('4 F return', pg_temp.try(pg_temp.ret_sql(k || 'RF', k || 'F', c, jsonb_build_array(pg_temp.ln(k || 'A1', 2), pg_temp.ln(k || 'B1', 2, 50)), 160)), 'OK');
  PERFORM pg_temp.eqt('4 D return', pg_temp.try(pg_temp.ret_sql(k || 'RD', k || 'D', c, jsonb_build_array(pg_temp.ln(k || 'A2', 2), pg_temp.ln(k || 'B2', 2, 50)), 160)), 'OK');
  PERFORM pg_temp.eqt('4 D equals F', pg_temp.billfp(k || 'D', '2'), pg_temp.billfp(k || 'F', '1'));
  PERFORM pg_temp.eq('4 batches restored', (SELECT jsonb_array_length(batch_restores) FROM public.sales_returns WHERE id = k || 'RD'), 2);
  PERFORM pg_temp.eq('4 no minted batch', (SELECT count(*) FROM public.product_batches WHERE product_id LIKE k || '_2' AND origin = 'ADJUSTMENT' AND note LIKE 'Sales return%'), 0);
  ok := ok || format('4: return A2+B2 after dispatch: batches put back like the twin; line costs %s',
                     (SELECT string_agg(cost_price::numeric(10,2)::text, ',' ORDER BY line_no) FROM public.sales_return_items WHERE return_id = k || 'RD'));

  -- ── 5. void both ─────────────────────────────────────────────────────────
  -- (return without a refund row: a credit return; void is allowed)
  PERFORM public.void_sale(k || 'F', 'dd', u);
  PERFORM public.void_sale(k || 'D', 'dd', u);
  PERFORM pg_temp.eqt('5 D equals F', pg_temp.billfp(k || 'D', '2'), pg_temp.billfp(k || 'F', '1'));
  -- 20270194: the 2 returned in step 4 went back to W2, the bill's own
  -- warehouse (before 20270194 they went to W1, the oldest, and this read 8).
  PERFORM pg_temp.eq('5 W2 A2 back', (SELECT quantity FROM public.inventory_balances WHERE product_id = k || 'A2' AND location_id = w2), 10);
  ok := ok || '5: void after dispatch: batches and stock back like the twin (W2 A 3->10: the 2 returned to W2, the bill''s warehouse (20270194), then the 5 not returned)'::text;

  -- ── 6. unvoid both ───────────────────────────────────────────────────────
  PERFORM public.unvoid_sale(k || 'F', 0, u);
  PERFORM public.unvoid_sale(k || 'D', 0, u);
  PERFORM pg_temp.eqt('6 D equals F', pg_temp.billfp(k || 'D', '2'), pg_temp.billfp(k || 'F', '1'));
  PERFORM pg_temp.eq('6 consumption back', (SELECT sum(qty_taken) FROM public.sale_batch_consumption WHERE sale_id = k || 'D'), 6);
  ok := ok || format('6: unvoid: taken again like the twin, totalCogs %s', (SELECT "totalCogs" FROM public.sales WHERE id = k || 'D'));

  -- ── 7. edit a dispatched bill (fresh twins, no return) ───────────────────
  PERFORM pg_temp.sell(k || 'F7', c, jsonb_build_array(pg_temp.ln(k || 'A3', 4)), 120, 'PICKUP');
  PERFORM pg_temp.sell(k || 'D7', c, jsonb_build_array(pg_temp.ln(k || 'A4', 4)), 120, 'DELIVERY');
  PERFORM public.dispatch_sale(k || 'D7', u);
  PERFORM public.edit_sale(p_id => k || 'F7', p_items => jsonb_build_array(pg_temp.ln(k || 'A3', 7), pg_temp.ln(k || 'C3', 1, 40)),
    p_total_amount => 250, p_payment_method => 'CREDIT', p_payment_status => 'UNPAID', p_paid_amount => 0,
    p_date => '2026-12-01', p_shop_id => c, p_user_id => u, p_tenant_id => t);
  PERFORM public.edit_sale(p_id => k || 'D7', p_items => jsonb_build_array(pg_temp.ln(k || 'A4', 7), pg_temp.ln(k || 'C4', 1, 40)),
    p_total_amount => 250, p_payment_method => 'CREDIT', p_payment_status => 'UNPAID', p_paid_amount => 0,
    p_date => '2026-12-01', p_shop_id => c, p_user_id => u, p_tenant_id => t);
  PERFORM pg_temp.eqt('7 D7 equals F7', pg_temp.billfp(k || 'D7', '4'), pg_temp.billfp(k || 'F7', '3'));
  PERFORM pg_temp.eq('7 cost', (SELECT "totalCogs" FROM public.sales WHERE id = k || 'D7'), 91);
  PERFORM pg_temp.eq('7 W2 A4', (SELECT quantity FROM public.inventory_balances WHERE product_id = k || 'A4' AND location_id = w2), 3);
  ok := ok || '7: edit after dispatch 4 -> 7 A + 1 C: batches, stock and cost (91) like the twin'::text;

  -- ── 8. return before dispatch: refused, nothing written ──────────────────
  PERFORM pg_temp.sell(k || 'D8', c, jsonb_build_array(pg_temp.ln(k || 'E1', 2, 60)), 120, 'DELIVERY');
  n1 := (SELECT count(*) FROM public.movement_log WHERE tenant_id = t);
  n2 := (SELECT count(*) FROM public.product_batches WHERE tenant_id = t);
  n3 := (SELECT count(*) FROM public.gl_journals WHERE tenant_id = t);
  n4 := (SELECT count(*) FROM public.sales_return_items WHERE tenant_id = t);
  v1 := (SELECT sum(quantity) FROM public.inventory_balances WHERE tenant_id = t);
  v2 := (SELECT sum(qty_remaining) FROM public.product_batches WHERE tenant_id = t);
  s := pg_temp.try(pg_temp.ret_sql(k || 'R8', k || 'D8', c, jsonb_build_array(pg_temp.ln(k || 'E1', 1, 60)), 60));
  PERFORM pg_temp.eqt('8 refused', s,
    '23514|RETURN_BEFORE_DISPATCH|This bill has not been dispatched yet. Dispatch it or edit the bill instead.');
  PERFORM pg_temp.eq('8 no return', (SELECT count(*) FROM public.sales_returns WHERE id = k || 'R8'), 0);
  PERFORM pg_temp.eq('8 no lines', (SELECT count(*) FROM public.sales_return_items WHERE tenant_id = t), n4);
  PERFORM pg_temp.eq('8 no movement', (SELECT count(*) FROM public.movement_log WHERE tenant_id = t), n1);
  PERFORM pg_temp.eq('8 no batch', (SELECT count(*) FROM public.product_batches WHERE tenant_id = t), n2);
  PERFORM pg_temp.eq('8 no journal', (SELECT count(*) FROM public.gl_journals WHERE tenant_id = t), n3);
  PERFORM pg_temp.eq('8 stock', (SELECT sum(quantity) FROM public.inventory_balances WHERE tenant_id = t), v1);
  PERFORM pg_temp.eq('8 batches', (SELECT sum(qty_remaining) FROM public.product_batches WHERE tenant_id = t), v2);
  PERFORM pg_temp.eq('8 no refund', (SELECT count(*) FROM public.client_refunds WHERE id = 'RFD-' || k || 'R8'), 0);
  -- walk-in too (the path that also pays back)
  PERFORM pg_temp.sell(k || 'D8w', NULL, jsonb_build_array(pg_temp.ln(k || 'E1', 1, 60)), 60, 'DELIVERY');
  PERFORM pg_temp.eqt('8 walk-in refused', split_part(pg_temp.try(pg_temp.ret_sql(k || 'R8w', k || 'D8w', NULL,
    jsonb_build_array(pg_temp.ln(k || 'E1', 1, 60)), 60)), '|', 2), 'RETURN_BEFORE_DISPATCH');
  PERFORM pg_temp.eq('8 walk-in no refund', (SELECT count(*) FROM public.client_refunds WHERE id = 'RFD-' || k || 'R8w'), 0);
  -- after dispatch the same return goes through
  PERFORM public.dispatch_sale(k || 'D8', u);
  PERFORM pg_temp.eqt('8 after dispatch', pg_temp.try(pg_temp.ret_sql(k || 'R8', k || 'D8', c, jsonb_build_array(pg_temp.ln(k || 'E1', 1, 60)), 60)), 'OK');
  PERFORM pg_temp.eq('8 restored from batch', (SELECT jsonb_array_length(batch_restores) FROM public.sales_returns WHERE id = k || 'R8'), 1);
  ok := ok || format('8: return before dispatch [%s]; nothing written (named and walk-in); after dispatch the same return ok, from its batch', s);

  -- ── 9. legacy: a return recorded before 20270193 ─────────────────────────
  PERFORM pg_temp.sell(k || 'D9', c, jsonb_build_array(pg_temp.ln(k || 'E2', 4, 60)), 240, 'DELIVERY');
  INSERT INTO public.sales_returns (id, tenant_id, sale_id, client_id, client_name, items, total_amount, reason, date)
  VALUES (k || 'R9', t, k || 'D9', c, 'dd client', jsonb_build_array(pg_temp.ln(k || 'E2', 1, 60)), 60, 'legacy', DATE '2026-12-02');
  PERFORM pg_temp.eqt('9 resend no-op', pg_temp.try(pg_temp.ret_sql(k || 'R9', k || 'D9', c, jsonb_build_array(pg_temp.ln(k || 'E2', 1, 60)), 60)), 'OK');
  PERFORM public.dispatch_sale(k || 'D9', u);
  PERFORM pg_temp.eq('9 every unit taken', (SELECT sum(qty_taken) FROM public.sale_batch_consumption WHERE sale_id = k || 'D9'), 4);
  PERFORM pg_temp.eq('9 cost', (SELECT "totalCogs" FROM public.sales WHERE id = k || 'D9'), 88);
  PERFORM pg_temp.eq('9 W2 E2', (SELECT quantity FROM public.inventory_balances WHERE product_id = k || 'E2' AND location_id = w2), 6);
  ok := ok || '9: legacy return before dispatch: its resend still a no-op; dispatch takes all 4 (cost 88), as the return already restocked its unit'::text;

  -- ── 10. pending bill voided ──────────────────────────────────────────────
  PERFORM pg_temp.sell(k || 'D10', c, jsonb_build_array(pg_temp.ln(k || 'E3', 2, 60)), 120, 'DELIVERY');
  n1 := (SELECT count(*) FROM public.movement_log WHERE tenant_id = t AND product_id = k || 'E3');
  PERFORM public.void_sale(k || 'D10', 'dd', u);
  PERFORM pg_temp.eq('10 void no stock', (SELECT quantity FROM public.inventory_balances WHERE product_id = k || 'E3' AND location_id = w2), 10);
  PERFORM pg_temp.eq('10 void no movement', (SELECT count(*) FROM public.movement_log WHERE tenant_id = t AND product_id = k || 'E3'), n1);
  s := pg_temp.try(format('SELECT public.dispatch_sale(%L, %L::uuid)', k || 'D10', u));
  PERFORM pg_temp.eqt('10 dispatch refused', s, '23514|BILL_IS_VOIDED|This bill is voided, so it cannot be dispatched.');
  PERFORM pg_temp.eq('10 refused wrote nothing', (SELECT count(*) FROM public.sale_batch_consumption WHERE sale_id = k || 'D10'), 0);
  PERFORM public.unvoid_sale(k || 'D10', 0, u);
  PERFORM pg_temp.eq('10 unvoid no stock', (SELECT quantity FROM public.inventory_balances WHERE product_id = k || 'E3' AND location_id = w2), 10);
  PERFORM pg_temp.eqt('10 still pending', (SELECT fulfillment_status FROM public.sales WHERE id = k || 'D10'), 'PENDING_DISPATCH');
  PERFORM public.dispatch_sale(k || 'D10', u);
  PERFORM pg_temp.eq('10 dispatched', (SELECT quantity FROM public.inventory_balances WHERE product_id = k || 'E3' AND location_id = w2), 8);
  PERFORM pg_temp.eq('10 cost', (SELECT "totalCogs" FROM public.sales WHERE id = k || 'D10'), 44);
  ok := ok || format('10: pending bill voided: no stock back; dispatch [%s]; unvoid takes nothing; then dispatch 2 at 22', s);

  -- ── 11. pending bill edited ──────────────────────────────────────────────
  PERFORM pg_temp.sell(k || 'D11', c, jsonb_build_array(pg_temp.ln(k || 'E4', 3, 60)), 180, 'DELIVERY');
  PERFORM public.edit_sale(p_id => k || 'D11', p_items => jsonb_build_array(pg_temp.ln(k || 'E4', 1, 60)),
    p_total_amount => 60, p_payment_method => 'CREDIT', p_payment_status => 'UNPAID', p_paid_amount => 0,
    p_date => '2026-12-01', p_shop_id => c, p_user_id => u, p_tenant_id => t);
  PERFORM pg_temp.eq('11 edit no stock', (SELECT quantity FROM public.inventory_balances WHERE product_id = k || 'E4' AND location_id = w2), 10);
  PERFORM public.dispatch_sale(k || 'D11', u);
  PERFORM pg_temp.eq('11 dispatch edited line', (SELECT quantity FROM public.inventory_balances WHERE product_id = k || 'E4' AND location_id = w2), 9);
  PERFORM pg_temp.eq('11 cost', (SELECT "totalCogs" FROM public.sales WHERE id = k || 'D11'), 22);
  ok := ok || '11: pending bill edited 3 -> 1: nothing moved; dispatch took 1 (cost 22)'::text;

  -- ── 12. signatures, grants ───────────────────────────────────────────────
  PERFORM pg_temp.eq('12 one dispatch_sale', (SELECT count(*) FROM pg_proc WHERE proname = 'dispatch_sale' AND pronamespace = 'public'::regnamespace), 1);
  PERFORM pg_temp.eq('12 one process_sales_return', (SELECT count(*) FROM pg_proc WHERE proname = 'process_sales_return' AND pronamespace = 'public'::regnamespace), 1);
  PERFORM pg_temp.eqt('12 dispatch grants', (SELECT proacl::text || prosecdef::text || provolatile::text FROM pg_proc WHERE oid = 'public.dispatch_sale(text,uuid)'::regprocedure),
                      '{postgres=X/postgres,authenticated=X/postgres,service_role=X/postgres}truev');
  -- process_sale's body changes for its own reasons (bill-date check, ...);
  -- what this test needs is that its cost loop is still the one dispatch
  -- copies. Structural, not an md5 pin of one version.
  PERFORM pg_temp.eq('12 one process_sale', (SELECT count(*) FROM pg_proc WHERE proname = 'process_sale' AND pronamespace = 'public'::regnamespace), 1);
  IF (SELECT pg_temp.cost_loop(prosrc) FROM pg_proc WHERE proname = 'process_sale' AND pronamespace = 'public'::regnamespace) IS NULL THEN
    RAISE EXCEPTION 'FAIL 12 cost loop: anchors not found once in process_sale';
  END IF;
  PERFORM pg_temp.eqt('12 process_sale cost loop = dispatch_sale cost loop',
                      (SELECT pg_temp.cost_loop(prosrc) FROM pg_proc WHERE proname = 'process_sale' AND pronamespace = 'public'::regnamespace),
                      (SELECT pg_temp.cost_loop_dispatch(prosrc) FROM pg_proc WHERE oid = 'public.dispatch_sale(text,uuid)'::regprocedure));
  ok := ok || '12: one signature each; grants, SECURITY DEFINER, VOLATILE kept; process_sale cost loop in step with dispatch'::text;

  RAISE EXCEPTION 'ALL OK: %', array_to_string(ok, ' || ');
END $t$;
