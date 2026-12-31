-- ==============================================================
-- A bill line can be returned only as many times as it was sold (20270191)
-- ==============================================================
-- One DO block ending in RAISE EXCEPTION ('ALL OK' with the figures, or
-- 'FAIL ...'), so nothing persists. Builds its own throwaway shop (fresh ids
-- every run: DELETE is a soft delete, so a reused id would silently no-op).
-- Run on DEV:  supabase db query --linked -f supabase/tests/return_qty_limit_test.sql
--
--   1  the reported fault: walk-in bill sold 1, two returns of 1 -> second
--      refused, nothing written (no return, no refund, stock unchanged)
--   2  resend of the first return: still a quiet no-op success, one refund
--   3  bill with two lines of one product (2 + 3) and a second product:
--      sold is summed per product; 4 back, then 2 refused ("Only 1"), then
--      0.5 + 0.5 in one return ok, then 1 more refused ("Only 0")
--   4  one return whose two lines of one product together pass the bill
--   5  a product that is not on the bill: "Only 0"
--   6  undo: named customer, return 2 of 2, a third refused, undo the return,
--      then 2 can be returned again
--   7  loose quantities: 1.5 sold, 0.7 + 0.8 ok, 0.1 refused; float noise
--      (0.30000000000000004 against 0.3) accepted
--   8  edited bill: 3 sold, edited to 2 -> 3 refused "Only 2", 2 ok
--   9  no bill (Create Document return): not limited
--  10  the old 10 positional arguments (till) resolve; one signature; grants
-- Two returns at once (row lock on the bill) is not testable in one block:
-- see the PR for the two-session run.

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

-- run a statement; 'OK' or '<SQLSTATE>|<HINT>|<message>|<detail>'
CREATE OR REPLACE FUNCTION pg_temp.try(p_sql text) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE m text; h text; c text; d text;
BEGIN
  EXECUTE p_sql;
  RETURN 'OK';
EXCEPTION WHEN OTHERS THEN
  GET STACKED DIAGNOSTICS m = MESSAGE_TEXT, h = PG_EXCEPTION_HINT, c = RETURNED_SQLSTATE, d = PG_EXCEPTION_DETAIL;
  RETURN c || '|' || COALESCE(h, '') || '|' || m || '|' || COALESCE(d, '');
END $$;

CREATE OR REPLACE FUNCTION pg_temp.as_user(p_user uuid) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('sub', p_user, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', p_user::text, true);
END $$;

CREATE OR REPLACE FUNCTION pg_temp.stock(p_product text) RETURNS numeric
LANGUAGE sql AS $$ SELECT COALESCE(sum(quantity), 0) FROM public.inventory_balances WHERE product_id = p_product $$;

-- one line: {"id","name","quantity","rate"}
CREATE OR REPLACE FUNCTION pg_temp.ln(p_pid text, p_qty numeric, p_rate numeric DEFAULT 10) RETURNS jsonb
LANGUAGE sql AS $$
  SELECT jsonb_build_object('id', p_pid, 'name', (SELECT name FROM public.products WHERE id = p_pid),
                            'quantity', p_qty, 'rate', p_rate, 'taxRate', 0, 'cess', 0);
$$;

CREATE OR REPLACE FUNCTION pg_temp.sell(p_id text, p_client text, p_items jsonb, p_total numeric, p_method text) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  PERFORM public.process_sale(
    p_id             => p_id,
    p_shop_id        => p_client,
    p_items          => p_items,
    p_total_amount   => p_total,
    p_payment_method => p_method,
    p_payment_status => CASE WHEN p_method = 'CREDIT' THEN 'UNPAID' ELSE 'PAID' END,
    p_date           => '2026-12-01',
    p_user_id        => current_setting('rq_test.user')::uuid,
    p_tenant_id      => current_setting('rq_test.tenant')::uuid,
    p_paid_amount    => CASE WHEN p_method = 'CREDIT' THEN 0 ELSE p_total END);
END $$;

-- the web / phone call (10 named parameters)
CREATE OR REPLACE FUNCTION pg_temp.ret_sql(p_id text, p_sale text, p_client text, p_items jsonb, p_amount numeric) RETURNS text
LANGUAGE sql AS $$
  SELECT format('SELECT public.process_sales_return(p_id => %L, p_tenant_id => %L::uuid, p_sale_id => %L, p_invoice_id => NULL,
                   p_client_id => %L, p_client_name => %L, p_items => %L::jsonb, p_total_amount => %s, p_reason => ''rq test'',
                   p_date => DATE ''2026-12-05'')',
                p_id, current_setting('rq_test.tenant'), p_sale, p_client,
                CASE WHEN p_client IS NULL THEN NULL ELSE 'rq client' END, p_items::text, p_amount);
$$;

DO $t$
DECLARE
  tag text := substr(md5(gen_random_uuid()::text), 1, 6);
  t   uuid := gen_random_uuid();  u uuid := gen_random_uuid();
  loc uuid := gen_random_uuid();
  k   text; c1 text; pb text; pm text; pr text; ps text; pl text; pf text;
  s   text; v numeric; n int;
  ok  text[] := ARRAY[]::text[];
  sig text := 'public.process_sales_return(text,uuid,text,text,text,text,jsonb,numeric,text,date,numeric,text)';
BEGIN
  k := 'RQT' || tag || '-';
  c1 := k || 'C1';
  pb := k || 'PB'; pm := k || 'PM'; pr := k || 'PR'; ps := k || 'PS'; pl := k || 'PL'; pf := k || 'PF';
  PERFORM set_config('rq_test.tenant', t::text, true);
  PERFORM set_config('rq_test.user', u::text, true);
  INSERT INTO public.tenants (id, name, slug) VALUES (t, 'Return limit test ' || tag, 'rq-test-' || tag);
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (u::text, 'rq owner', t, ARRAY['OWNER']);
  PERFORM pg_temp.as_user(u);
  INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance, is_default)
  VALUES (k || 'CASH', t, 'Cash', 'CASH', 0, true);
  INSERT INTO public.inventory_locations (id, tenant_id, name, type) VALUES (loc, t, 'Main store', 'WAREHOUSE');
  INSERT INTO public.products (id, tenant_id, name, "sellingPrice", "costPrice", stock) VALUES
    (pb, t, 'rq bread', 10, 0, 0), (pm, t, 'rq milk', 10, 0, 0), (pr, t, 'rq rice', 10, 0, 0),
    (ps, t, 'rq sugar', 10, 0, 0), (pl, t, 'rq loose dal', 10, 0, 0), (pf, t, 'rq flour', 10, 0, 0);
  INSERT INTO public.clients (id, tenant_id, name, credit_limit) VALUES (c1, t, 'rq client', 0);

  -- ── 1. the fault: walk-in sold 1 bread, two returns of 1 ─────────────────
  PERFORM pg_temp.sell(k || 'S1', NULL, jsonb_build_array(pg_temp.ln(pb, 1)), 10, 'CASH');
  PERFORM pg_temp.eqt('1 first return', pg_temp.try(pg_temp.ret_sql(k || 'R1a', k || 'S1', NULL,
    jsonb_build_array(pg_temp.ln(pb, 1)), 10)), 'OK');
  v := pg_temp.stock(pb);
  s := pg_temp.try(pg_temp.ret_sql(k || 'R1b', k || 'S1', NULL, jsonb_build_array(pg_temp.ln(pb, 1)), 10));
  PERFORM pg_temp.eqt('1 second refused', s,
    '23514|RETURN_QTY_EXCEEDS_SOLD|Only 0 of rq bread left to return on this bill.|Sold 1, already returned 1, this return asks for 1.');
  PERFORM pg_temp.eq('1 no second return', (SELECT count(*) FROM public.sales_returns WHERE id = k || 'R1b'), 0);
  PERFORM pg_temp.eq('1 no second lines', (SELECT count(*) FROM public.sales_return_items WHERE return_id = k || 'R1b'), 0);
  PERFORM pg_temp.eq('1 no second refund', (SELECT count(*) FROM public.client_refunds WHERE id = 'RFD-' || k || 'R1b'), 0);
  PERFORM pg_temp.eq('1 one refund', (SELECT count(*) FROM public.client_refunds WHERE tenant_id = t AND deleted_at IS NULL), 1);
  PERFORM pg_temp.eq('1 stock unchanged', pg_temp.stock(pb), v);
  ok := ok || format('1: sold 1; R1a ok; R1b refused [%s]; returns %s, refunds %s, stock %s',
                     s, (SELECT count(*) FROM public.sales_returns WHERE tenant_id = t),
                     (SELECT count(*) FROM public.client_refunds WHERE tenant_id = t), v);

  -- ── 2. resend of R1a: quiet no-op, still one refund ──────────────────────
  PERFORM pg_temp.eqt('2 resend', pg_temp.try(pg_temp.ret_sql(k || 'R1a', k || 'S1', NULL,
    jsonb_build_array(pg_temp.ln(pb, 1)), 10)), 'OK');
  PERFORM pg_temp.eq('2 one refund', (SELECT count(*) FROM public.client_refunds WHERE tenant_id = t AND deleted_at IS NULL), 1);
  PERFORM pg_temp.eq('2 stock', pg_temp.stock(pb), v);
  ok := ok || '2: resend of R1a -> OK, refunds still 1, stock unchanged'::text;

  -- ── 3. two lines of one product (2 + 3) and a second product ─────────────
  PERFORM pg_temp.sell(k || 'S3', NULL, jsonb_build_array(pg_temp.ln(pm, 2), pg_temp.ln(pr, 1), pg_temp.ln(pm, 3)), 60, 'CASH');
  PERFORM pg_temp.eqt('3 four back', pg_temp.try(pg_temp.ret_sql(k || 'R3a', k || 'S3', NULL,
    jsonb_build_array(pg_temp.ln(pm, 4)), 40)), 'OK');
  s := pg_temp.try(pg_temp.ret_sql(k || 'R3b', k || 'S3', NULL, jsonb_build_array(pg_temp.ln(pr, 1), pg_temp.ln(pm, 2)), 30));
  PERFORM pg_temp.eqt('3 two refused', s,
    '23514|RETURN_QTY_EXCEEDS_SOLD|Only 1 of rq milk left to return on this bill.|Sold 5, already returned 4, this return asks for 2.');
  PERFORM pg_temp.eq('3 rice not returned either', (SELECT count(*) FROM public.sales_returns WHERE id = k || 'R3b'), 0);
  PERFORM pg_temp.eqt('3 half + half', pg_temp.try(pg_temp.ret_sql(k || 'R3c', k || 'S3', NULL,
    jsonb_build_array(pg_temp.ln(pm, 0.5), pg_temp.ln(pr, 1), pg_temp.ln(pm, 0.5)), 20)), 'OK');
  s := pg_temp.try(pg_temp.ret_sql(k || 'R3d', k || 'S3', NULL, jsonb_build_array(pg_temp.ln(pm, 1)), 10));
  PERFORM pg_temp.eqt('3 nothing left', split_part(s, '|', 3), 'Only 0 of rq milk left to return on this bill.');
  ok := ok || format('3: milk 2+3 sold; 4 back ok; 2 more refused; 0.5+0.5 (+ rice 1) ok; 1 more [%s]', s);

  -- ── 4. one return, two lines of one product, together over the bill ──────
  PERFORM pg_temp.sell(k || 'S4', NULL, jsonb_build_array(pg_temp.ln(ps, 2)), 20, 'CASH');
  s := pg_temp.try(pg_temp.ret_sql(k || 'R4', k || 'S4', NULL, jsonb_build_array(pg_temp.ln(ps, 2), pg_temp.ln(ps, 1)), 30));
  PERFORM pg_temp.eqt('4 refused', s,
    '23514|RETURN_QTY_EXCEEDS_SOLD|Only 2 of rq sugar left to return on this bill.|Sold 2, already returned 0, this return asks for 3.');

  -- ── 5. a product not on the bill ─────────────────────────────────────────
  s := pg_temp.try(pg_temp.ret_sql(k || 'R5', k || 'S4', NULL, jsonb_build_array(pg_temp.ln(pf, 1)), 10));
  PERFORM pg_temp.eqt('5 refused', split_part(s, '|', 3), 'Only 0 of rq flour left to return on this bill.');
  ok := ok || format('4: two lines 2+1 of sugar (sold 2) refused; 5: flour not on bill refused [%s]', split_part(s, '|', 3));

  -- ── 6. undo frees the units again (named customer, credit return) ────────
  PERFORM pg_temp.sell(k || 'S6', c1, jsonb_build_array(pg_temp.ln(pb, 2)), 20, 'CREDIT');
  PERFORM pg_temp.eqt('6 return 2', pg_temp.try(pg_temp.ret_sql(k || 'R6a', k || 'S6', c1,
    jsonb_build_array(pg_temp.ln(pb, 2)), 20)), 'OK');
  PERFORM pg_temp.eqt('6 third refused', split_part(pg_temp.try(pg_temp.ret_sql(k || 'R6b', k || 'S6', c1,
    jsonb_build_array(pg_temp.ln(pb, 1)), 10)), '|', 2), 'RETURN_QTY_EXCEEDS_SOLD');
  PERFORM public.reverse_sales_return(k || 'R6a', t);
  PERFORM pg_temp.eqt('6 after undo', pg_temp.try(pg_temp.ret_sql(k || 'R6c', k || 'S6', c1,
    jsonb_build_array(pg_temp.ln(pb, 2)), 20)), 'OK');
  ok := ok || '6: 2 of 2 back; 1 more refused; undo; 2 back again ok'::text;

  -- ── 7. loose quantities ──────────────────────────────────────────────────
  PERFORM pg_temp.sell(k || 'S7', NULL, jsonb_build_array(pg_temp.ln(pl, 1.5), pg_temp.ln(pf, 0.3)), 18, 'CASH');
  PERFORM pg_temp.eqt('7 0.7', pg_temp.try(pg_temp.ret_sql(k || 'R7a', k || 'S7', NULL, jsonb_build_array(pg_temp.ln(pl, 0.7)), 7)), 'OK');
  PERFORM pg_temp.eqt('7 0.8', pg_temp.try(pg_temp.ret_sql(k || 'R7b', k || 'S7', NULL, jsonb_build_array(pg_temp.ln(pl, 0.8)), 8)), 'OK');
  s := pg_temp.try(pg_temp.ret_sql(k || 'R7c', k || 'S7', NULL, jsonb_build_array(pg_temp.ln(pl, 0.1)), 1));
  PERFORM pg_temp.eqt('7 0.1 refused', s,
    '23514|RETURN_QTY_EXCEEDS_SOLD|Only 0 of rq loose dal left to return on this bill.|Sold 1.5, already returned 1.5, this return asks for 0.1.');
  PERFORM pg_temp.eqt('7 float noise', pg_temp.try(pg_temp.ret_sql(k || 'R7d', k || 'S7', NULL,
    jsonb_build_array(jsonb_build_object('id', pf, 'name', 'rq flour', 'quantity', 0.30000000000000004, 'rate', 10, 'taxRate', 0, 'cess', 0)), 3)), 'OK');
  ok := ok || format('7: 1.5 sold; 0.7 + 0.8 ok; 0.1 [%s]; 0.30000000000000004 of 0.3 ok', split_part(s, '|', 3));

  -- ── 8. edited bill: 3 sold, edited to 2 ──────────────────────────────────
  PERFORM pg_temp.sell(k || 'S8', c1, jsonb_build_array(pg_temp.ln(pr, 3)), 30, 'CREDIT');
  PERFORM public.edit_sale(p_id => k || 'S8', p_items => jsonb_build_array(pg_temp.ln(pr, 2)), p_total_amount => 20,
    p_payment_method => 'CREDIT', p_payment_status => 'UNPAID', p_paid_amount => 0, p_date => '2026-12-01',
    p_shop_id => c1, p_user_id => u, p_tenant_id => t);
  s := pg_temp.try(pg_temp.ret_sql(k || 'R8a', k || 'S8', c1, jsonb_build_array(pg_temp.ln(pr, 3)), 30));
  PERFORM pg_temp.eqt('8 three refused', split_part(s, '|', 3), 'Only 2 of rq rice left to return on this bill.');
  PERFORM pg_temp.eqt('8 two ok', pg_temp.try(pg_temp.ret_sql(k || 'R8b', k || 'S8', c1, jsonb_build_array(pg_temp.ln(pr, 2)), 20)), 'OK');
  ok := ok || format('8: 3 sold, edited to 2; 3 [%s]; 2 ok', split_part(s, '|', 3));

  -- ── 9. no bill: not limited ──────────────────────────────────────────────
  PERFORM pg_temp.eqt('9 no bill', pg_temp.try(pg_temp.ret_sql(k || 'R9', NULL, c1, jsonb_build_array(pg_temp.ln(pf, 10)), 100)), 'OK');
  ok := ok || '9: return of 10 with no bill ok'::text;

  -- ── 10. till's 10 positional arguments; signature; grants ────────────────
  PERFORM pg_temp.sell(k || 'S10', NULL, jsonb_build_array(pg_temp.ln(pm, 1)), 10, 'CASH');
  PERFORM public.process_sales_return(k || 'R10a', t, k || 'S10', NULL, NULL, NULL,
    jsonb_build_array(pg_temp.ln(pm, 1)), 10, 'rq test', DATE '2026-12-05');
  s := pg_temp.try(format('SELECT public.process_sales_return(%L, %L::uuid, %L, NULL, NULL, NULL, %L::jsonb, 10, ''rq'', DATE ''2026-12-05'')',
                          k || 'R10b', t, k || 'S10', jsonb_build_array(pg_temp.ln(pm, 1))::text));
  PERFORM pg_temp.eqt('10 positional refused', split_part(s, '|', 2), 'RETURN_QTY_EXCEEDS_SOLD');
  PERFORM pg_temp.eq('10 one signature', (SELECT count(*) FROM pg_proc WHERE proname = 'process_sales_return' AND pronamespace = 'public'::regnamespace), 1);
  PERFORM pg_temp.eqt('10 grants', (SELECT proacl::text FROM pg_proc WHERE oid = sig::regprocedure),
                      '{postgres=X/postgres,authenticated=X/postgres,service_role=X/postgres}');
  PERFORM pg_temp.eqt('10 definer/volatile', (SELECT prosecdef::text || provolatile::text FROM pg_proc WHERE oid = sig::regprocedure), 'truev');
  ok := ok || '10: 10 positional args ok then refused; one signature; grants, SECURITY DEFINER, VOLATILE kept'::text;

  n := (SELECT count(*) FROM public.sales_returns WHERE tenant_id = t);
  RAISE EXCEPTION 'ALL OK (% returns standing, % refunds): %', n,
    (SELECT count(*) FROM public.client_refunds WHERE tenant_id = t AND deleted_at IS NULL), array_to_string(ok, ' || ');
END $t$;
