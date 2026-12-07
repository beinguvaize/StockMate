-- ==============================================================
-- Delete a bill, a client, a purchase: what goes, what is refused
-- ==============================================================
-- Exercises 20270133..20270136 through the real functions and triggers. One DO
-- block ending in RAISE EXCEPTION ('ALL OK ...' or 'FAIL ...'), so nothing
-- persists. Builds its own throwaway shop, fresh ids per run. Run on DEV.
--
-- delete_sale
--   S1 credit bill with goods: balance drops by the bill, stock back, sale AND
--      its INV- invoice deleted, cash book untouched, GL nets to zero
--   S2 retry of S1: no error, nothing moves
--   S3 bill with a live return: refused BILL_HAS_RETURN, nothing moves
--   S4 bill issued as a GST invoice: refused BILL_IS_GST_INVOICE
--   S5 ordinary credit bill whose INV- invoice has an IRN pending:
--      refused BILL_HAS_IRN; FAILED irn: allowed
--   S6 cash bill paid at the counter for a client: balance unchanged, its
--      cash-book entry removed
--   S7 INVENTORY user: refused BILL_DELETE_NOT_ALLOWED
--   S8 another shop's user: void_sale and delete_sale say Access denied
-- client delete guard
--   C1 owes: PATCH-style update refused CLIENT_OWES; DELETE refused too
--   C2 advance: refused CLIENT_HAS_ADVANCE
--   C3 settled: deleted
--   C4 restore running: allowed
-- delete_purchase
--   P1 credit bill 1000 for 10, 300 paid with it (paid_amount; cash OUT 300):
--      stock -10, batch closed, supplier balance -700, no cash rows, no journal
--   P2 retry of P1: already_deleted, nothing moves
--   P3 later payment against the bill: refused PURCHASE_HAS_PAYMENTS; after
--      delete_supplier_payment the delete goes, balance exact (0)
--   P4 goods partly sold: refused PURCHASE_GOODS_USED, nothing moves
--   P5 purchase return: refused PURCHASE_HAS_RETURN
--   P6 paid-now (cash) bill: cash OUT removed, supplier balance untouched
--   P7 two-line bill: whole bill deleted by one call, both lines' stock out
--   P8 SALES user: refused BILL_DELETE_NOT_ALLOWED
--   P9 unknown id (the phone's '__phone_probe__'): { not_found: true }
-- GL: every journal of the shop balances at the end.

CREATE OR REPLACE FUNCTION pg_temp.eq(p_label text, p_got numeric, p_want numeric) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  IF p_got IS DISTINCT FROM p_want THEN RAISE EXCEPTION 'FAIL %: got % want %', p_label, p_got, p_want; END IF;
END $$;

CREATE OR REPLACE FUNCTION pg_temp.is_true(p_label text, p_got boolean) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  IF p_got IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL %', p_label; END IF;
END $$;

-- Runs p_sql and expects a refusal carrying HINT p_hint. The statement's
-- writes are rolled back by the subtransaction either way.
CREATE OR REPLACE FUNCTION pg_temp.refused(p_label text, p_sql text, p_hint text) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE v_hint text; v_msg text;
BEGIN
  BEGIN
    EXECUTE p_sql;
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_hint = PG_EXCEPTION_HINT, v_msg = MESSAGE_TEXT;
    IF p_hint IS NULL THEN
      IF v_msg NOT ILIKE '%access denied%' THEN RAISE EXCEPTION 'FAIL %: refused with "%"', p_label, v_msg; END IF;
    ELSIF v_hint IS DISTINCT FROM p_hint THEN
      RAISE EXCEPTION 'FAIL %: refused with hint % ("%"), want %', p_label, v_hint, v_msg, p_hint;
    END IF;
    RETURN v_msg;
  END;
  RAISE EXCEPTION 'FAIL %: not refused', p_label;
END $$;

CREATE OR REPLACE FUNCTION pg_temp.as_user(p_user uuid) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('sub', p_user, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', p_user::text, true);
END $$;

CREATE OR REPLACE FUNCTION pg_temp.stock(p_product text) RETURNS numeric
LANGUAGE sql AS $$ SELECT COALESCE(sum(quantity), 0) FROM public.inventory_balances WHERE product_id = p_product $$;

CREATE OR REPLACE FUNCTION pg_temp.client_bal(p_client text) RETURNS numeric
LANGUAGE sql AS $$ SELECT public._client_balance(tenant_id, id) FROM public.clients WHERE id = p_client $$;

-- Net of every GL line posted for a source, per account, summed as |net|:
-- 0 means nothing is left on the books for it.
CREATE OR REPLACE FUNCTION pg_temp.gl_left(p_ref text) RETURNS numeric
LANGUAGE sql AS $$
  SELECT COALESCE(sum(abs(n)), 0) FROM (
    SELECT sum(COALESCE(l.debit, 0) - COALESCE(l.credit, 0)) n
      FROM public.gl_journals g JOIN public.gl_lines l ON l.journal_id = g.id
     WHERE g.reference_id = p_ref GROUP BY l.account_id) x
$$;

DO $t$
DECLARE
  tag text := substr(md5(gen_random_uuid()::text), 1, 6);
  t uuid := gen_random_uuid(); u uuid := gen_random_uuid();
  u_inv uuid := gen_random_uuid(); u_sales uuid := gen_random_uuid();
  t2 uuid := gen_random_uuid(); u2 uuid := gen_random_uuid();
  k text; loc uuid := gen_random_uuid();
  p1 text; p2 text; sup text; c1 text; c2 text; c3 text; c4 text;
  v numeric; v2 numeric; ts timestamptz; ts_bal numeric; r jsonb; m text;
  ok text[] := ARRAY[]::text[];
BEGIN
  k := 'EDT' || tag || '-';
  p1 := k || 'PRD1'; p2 := k || 'PRD2'; sup := k || 'SUP';
  c1 := k || 'C1'; c2 := k || 'C2'; c3 := k || 'C3'; c4 := k || 'C4';

  INSERT INTO public.tenants (id, name, slug) VALUES (t, 'Edit delete test ' || tag, 'ed-test-' || tag);
  INSERT INTO public.tenants (id, name, slug) VALUES (t2, 'Edit delete other ' || tag, 'ed-other-' || tag);
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES
    (u::text, 'ed owner', t, ARRAY['OWNER']),
    (u_inv::text, 'ed stock', t, ARRAY['INVENTORY']),
    (u_sales::text, 'ed counter', t, ARRAY['SALES']),
    (u2::text, 'other owner', t2, ARRAY['OWNER']);
  PERFORM pg_temp.as_user(u);
  INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance, is_default) VALUES (k || 'CASH', t, 'Cash', 'CASH', 0, true);
  INSERT INTO public.inventory_locations (id, tenant_id, name, type) VALUES (loc, t, 'Main store', 'WAREHOUSE');
  INSERT INTO public.products (id, tenant_id, name, "sellingPrice", "costPrice", stock) VALUES
    (p1, t, 'ed atta', 250, 0, 0), (p2, t, 'ed oil', 400, 0, 0);
  INSERT INTO public.suppliers (id, tenant_id, name, balance) VALUES (sup, t, 'ed supplier', 0);
  INSERT INTO public.clients (id, tenant_id, name) VALUES (c1, t, 'ed client 1'), (c2, t, 'ed client 2'),
    (c3, t, 'ed client 3'), (c4, t, 'ed client 4');

  -- Stock to sell from: 100 atta, 100 oil (cash purchases).
  PERFORM public.process_purchase(k || 'PUR0A', p1, 100, 10000, sup, 'CASH', '2026-11-01', NULL, u::text, NULL, t);
  PERFORM public.process_purchase(k || 'PUR0B', p2, 100, 20000, sup, 'CASH', '2026-11-01', NULL, u::text, NULL, t);
  PERFORM pg_temp.eq('setup stock', pg_temp.stock(p1), 100);

  -- ── delete_sale ───────────────────────────────────────────────────────
  -- S1
  PERFORM public.process_sale(p_id => k || 'S1', p_shop_id => c1,
    p_items => jsonb_build_array(jsonb_build_object('id', p1, 'quantity', 4, 'name', 'ed atta', 'rate', 250),
                                 jsonb_build_object('id', p2, 'quantity', 5, 'name', 'ed oil', 'rate', 400)),
    p_total_amount => 3000, p_payment_method => 'CREDIT', p_payment_status => 'UNPAID',
    p_date => '2026-11-08', p_user_id => u, p_tenant_id => t);
  PERFORM pg_temp.eq('S1 stock sold', pg_temp.stock(p1), 96);
  PERFORM pg_temp.eq('S1 owes', pg_temp.client_bal(c1), 3000);
  PERFORM pg_temp.is_true('S1 has numbered INV- invoice',
    EXISTS (SELECT 1 FROM public.invoices WHERE id = 'INV-' || k || 'S1' AND invoice_number IS NOT NULL));
  PERFORM public.delete_sale(k || 'S1', t, u);
  PERFORM pg_temp.eq('S1 owes after', pg_temp.client_bal(c1), 0);
  PERFORM pg_temp.eq('S1 stored balance', (SELECT outstanding_balance FROM public.clients WHERE id = c1), 0);
  PERFORM pg_temp.eq('S1 atta back', pg_temp.stock(p1), 100);
  PERFORM pg_temp.eq('S1 oil back', pg_temp.stock(p2), 100);
  PERFORM pg_temp.is_true('S1 sale deleted', (SELECT deleted_at IS NOT NULL AND voided_at IS NOT NULL FROM public.sales WHERE id = k || 'S1'));
  PERFORM pg_temp.is_true('S1 invoice deleted', (SELECT deleted_at IS NOT NULL FROM public.invoices WHERE id = 'INV-' || k || 'S1'));
  PERFORM pg_temp.eq('S1 cash rows', (SELECT count(*) FROM public.account_transactions WHERE ref_id = k || 'S1'), 0);
  PERFORM pg_temp.eq('S1 GL left', pg_temp.gl_left(k || 'S1'), 0);
  ok := ok || 'S1 credit bill 3000: owes 3000 -> 0 (stored and server), stock back 4+5, sale + INV- invoice deleted, GL nets 0'::text;

  -- S2
  SELECT deleted_at INTO ts FROM public.sales WHERE id = k || 'S1';
  PERFORM public.delete_sale(k || 'S1', t, u);
  PERFORM pg_temp.is_true('S2 deleted_at unchanged', (SELECT deleted_at = ts FROM public.sales WHERE id = k || 'S1'));
  PERFORM pg_temp.eq('S2 stock unchanged', pg_temp.stock(p1), 100);
  ok := ok || 'S2 retry: no error, deleted_at and stock unchanged'::text;

  -- S3
  PERFORM public.process_sale(p_id => k || 'S3', p_shop_id => c1,
    p_items => jsonb_build_array(jsonb_build_object('id', p1, 'quantity', 2, 'name', 'ed atta', 'rate', 250)),
    p_total_amount => 500, p_payment_method => 'CREDIT', p_payment_status => 'UNPAID',
    p_date => '2026-11-09', p_user_id => u, p_tenant_id => t);
  PERFORM public.process_sales_return(k || 'R3', t, k || 'S3', NULL, c1, 'ed client 1',
    jsonb_build_array(jsonb_build_object('id', p1, 'quantity', 1, 'name', 'ed atta', 'rate', 250)), 250, 'test', DATE '2026-11-10');
  v := pg_temp.stock(p1); v2 := pg_temp.client_bal(c1);
  m := pg_temp.refused('S3', format('SELECT public.delete_sale(%L, %L::uuid, %L::uuid)', k || 'S3', t, u), 'BILL_HAS_RETURN');
  PERFORM pg_temp.eq('S3 stock unchanged', pg_temp.stock(p1), v);
  PERFORM pg_temp.eq('S3 balance unchanged', pg_temp.client_bal(c1), v2);
  PERFORM pg_temp.is_true('S3 sale live', (SELECT deleted_at IS NULL AND voided_at IS NULL FROM public.sales WHERE id = k || 'S3'));
  ok := ok || ('S3 bill with a return refused: "' || m || '"');

  -- S4
  PERFORM public.process_sale(p_id => k || 'S4', p_shop_id => c2, p_items => '[]'::jsonb,
    p_total_amount => 1000, p_payment_method => 'CASH', p_payment_status => 'PAID',
    p_date => '2026-11-09', p_user_id => u, p_tenant_id => t);
  PERFORM public.convert_sale_to_invoice(k || 'S4', u, c2, 'ed client 2', '29ABCDE1234F1Z5');
  m := pg_temp.refused('S4', format('SELECT public.delete_sale(%L, %L::uuid, %L::uuid)', k || 'S4', t, u), 'BILL_IS_GST_INVOICE');
  PERFORM pg_temp.is_true('S4 sale live', (SELECT deleted_at IS NULL FROM public.sales WHERE id = k || 'S4'));
  ok := ok || ('S4 GST invoice refused: "' || m || '"');

  -- S5
  PERFORM public.process_sale(p_id => k || 'S5', p_shop_id => c2, p_items => '[]'::jsonb,
    p_total_amount => 700, p_payment_method => 'CREDIT', p_payment_status => 'UNPAID',
    p_date => '2026-11-09', p_user_id => u, p_tenant_id => t);
  UPDATE public.invoices SET irn_status = 'PENDING' WHERE id = 'INV-' || k || 'S5';
  m := pg_temp.refused('S5', format('SELECT public.delete_sale(%L, %L::uuid, %L::uuid)', k || 'S5', t, u), 'BILL_HAS_IRN');
  UPDATE public.invoices SET irn_status = 'FAILED' WHERE id = 'INV-' || k || 'S5';
  PERFORM public.delete_sale(k || 'S5', t, u);
  PERFORM pg_temp.is_true('S5 deleted once IRN failed', (SELECT deleted_at IS NOT NULL FROM public.sales WHERE id = k || 'S5'));
  ok := ok || ('S5 IRN pending refused ("' || m || '"); IRN failed: deleted');

  -- S6
  v2 := pg_temp.client_bal(c2);
  PERFORM public.process_sale(p_id => k || 'S6', p_shop_id => c2, p_items => '[]'::jsonb,
    p_total_amount => 1200, p_payment_method => 'UPI', p_payment_status => 'PAID',
    p_date => '2026-11-18', p_user_id => u, p_tenant_id => t);
  PERFORM pg_temp.eq('S6 cash-book entry', (SELECT sum(amount) FROM public.account_transactions WHERE ref_id = k || 'S6'), 1200);
  PERFORM public.delete_sale(k || 'S6', t, u);
  PERFORM pg_temp.eq('S6 balance unchanged', pg_temp.client_bal(c2), v2);
  PERFORM pg_temp.eq('S6 entry removed', (SELECT count(*) FROM public.account_transactions WHERE ref_id = k || 'S6'), 0);
  PERFORM pg_temp.eq('S6 GL left', pg_temp.gl_left(k || 'S6'), 0);
  ok := ok || 'S6 UPI bill paid at the counter: balance unchanged, its 1200 entry removed, GL nets 0'::text;

  -- S7
  PERFORM pg_temp.as_user(u_inv);
  m := pg_temp.refused('S7', format('SELECT public.delete_sale(%L, %L::uuid, %L::uuid)', k || 'S3', t, u_inv), 'BILL_DELETE_NOT_ALLOWED');
  PERFORM pg_temp.as_user(u);
  ok := ok || ('S7 INVENTORY user refused: "' || m || '"');

  -- S8
  PERFORM pg_temp.as_user(u2);
  PERFORM set_config('request.jwt.claim.role', 'authenticated', true);
  m := pg_temp.refused('S8 void', format('SELECT public.void_sale(%L)', k || 'S3'), NULL);
  m := pg_temp.refused('S8 delete', format('SELECT public.delete_sale(%L, %L::uuid, NULL)', k || 'S3', t), NULL);
  PERFORM pg_temp.as_user(u);
  PERFORM pg_temp.is_true('S8 untouched', (SELECT voided_at IS NULL FROM public.sales WHERE id = k || 'S3'));
  ok := ok || 'S8 another shop''s user: void_sale and delete_sale Access denied, bill untouched'::text;

  -- ── client delete guard ───────────────────────────────────────────────
  -- C1: c1 still owes the S3 bill less its return (250)
  PERFORM pg_temp.eq('C1 owes', pg_temp.client_bal(c1), 250);
  m := pg_temp.refused('C1 update', format('UPDATE public.clients SET deleted_at = now() WHERE id = %L', c1), 'CLIENT_OWES');
  PERFORM pg_temp.refused('C1 delete', format('DELETE FROM public.clients WHERE id = %L', c1), 'CLIENT_OWES');
  PERFORM pg_temp.is_true('C1 live', (SELECT deleted_at IS NULL FROM public.clients WHERE id = c1));
  ok := ok || ('C1 owes 250: update and DELETE both refused: "' || m || '"');

  -- C2: an advance (payment with no bill)
  PERFORM public.settle_client_payment(k || 'CP3', t, c3, 500, DATE '2026-11-12', 'CASH', NULL, NULL);
  PERFORM pg_temp.eq('C2 advance', pg_temp.client_bal(c3), -500);
  m := pg_temp.refused('C2', format('UPDATE public.clients SET deleted_at = now() WHERE id = %L', c3), 'CLIENT_HAS_ADVANCE');
  ok := ok || ('C2 advance 500 refused: "' || m || '"');

  -- C3
  UPDATE public.clients SET deleted_at = now() WHERE id = c4;
  PERFORM pg_temp.is_true('C3 deleted', (SELECT deleted_at IS NOT NULL FROM public.clients WHERE id = c4));
  ok := ok || 'C3 settled client deleted'::text;

  -- C4
  PERFORM set_config('app.restoring', 'on', true);
  UPDATE public.clients SET deleted_at = now() WHERE id = c1;
  PERFORM pg_temp.is_true('C4 restore', (SELECT deleted_at IS NOT NULL FROM public.clients WHERE id = c1));
  UPDATE public.clients SET deleted_at = NULL WHERE id = c1;
  PERFORM set_config('app.restoring', '', true);
  ok := ok || 'C4 restore running: guard stands aside'::text;

  -- ── delete_purchase ───────────────────────────────────────────────────
  -- P1
  UPDATE public.suppliers SET balance = 0 WHERE id = sup;
  v := pg_temp.stock(p1);
  PERFORM public.process_purchase(k || 'PUR1', p1, 10, 1000, sup, 'CREDIT', '2026-11-20', NULL, u::text, NULL, t, NULL, 300);
  PERFORM pg_temp.eq('P1 stock in', pg_temp.stock(p1), v + 10);
  PERFORM pg_temp.eq('P1 supplier owes', (SELECT balance FROM public.suppliers WHERE id = sup), 700);
  PERFORM pg_temp.eq('P1 paid with bill', (SELECT sum(amount) FROM public.account_transactions WHERE ref_type = 'PURCHASE' AND ref_id = k || 'PUR1'), 300);
  r := public.delete_purchase(t, k || 'PUR1');
  PERFORM pg_temp.eq('P1 lines', (r->>'deleted_lines')::numeric, 1);
  PERFORM pg_temp.eq('P1 stock out', pg_temp.stock(p1), v);
  PERFORM pg_temp.eq('P1 supplier balance', (SELECT balance FROM public.suppliers WHERE id = sup), 0);
  PERFORM pg_temp.is_true('P1 batch closed', (SELECT bool_and(qty_remaining = 0 AND deleted_at IS NOT NULL) FROM public.product_batches WHERE purchase_id = k || 'PUR1'));
  PERFORM pg_temp.eq('P1 cash rows', (SELECT count(*) FROM public.account_transactions WHERE ref_id = k || 'PUR1'), 0);
  PERFORM pg_temp.eq('P1 GL left', pg_temp.gl_left(k || 'PUR1'), 0);
  PERFORM pg_temp.eq('P1 costPrice', (SELECT "costPrice" FROM public.products WHERE id = p1), 100);
  ok := ok || 'P1 credit 1000 for 10, 300 paid with it: stock -10, batch closed, supplier 700 -> 0, its 300 cash OUT and GL gone, costPrice 100'::text;

  -- P2
  r := public.delete_purchase(t, k || 'PUR1');
  PERFORM pg_temp.is_true('P2 already', (r->>'already_deleted')::boolean);
  PERFORM pg_temp.eq('P2 stock', pg_temp.stock(p1), v);
  PERFORM pg_temp.eq('P2 balance', (SELECT balance FROM public.suppliers WHERE id = sup), 0);
  ok := ok || 'P2 retry: already_deleted, nothing moves'::text;

  -- P3
  PERFORM public.process_purchase(k || 'PUR3', p1, 5, 500, sup, 'CREDIT', '2026-11-21', NULL, u::text, NULL, t);
  PERFORM public.settle_purchase_payment(k || 'SP3', t, sup, k || 'PUR3', 200, 'CASH', DATE '2026-11-22');
  PERFORM pg_temp.eq('P3 owes', (SELECT balance FROM public.suppliers WHERE id = sup), 300);
  m := pg_temp.refused('P3', format('SELECT public.delete_purchase(%L::uuid, %L)', t, k || 'PUR3'), 'PURCHASE_HAS_PAYMENTS');
  PERFORM pg_temp.eq('P3 stock unchanged', pg_temp.stock(p1), v + 5);
  PERFORM public.delete_supplier_payment(t, k || 'SP3');
  PERFORM pg_temp.eq('P3 owes after payment delete', (SELECT balance FROM public.suppliers WHERE id = sup), 500);
  r := public.delete_purchase(t, k || 'PUR3');
  PERFORM pg_temp.eq('P3 balance', (SELECT balance FROM public.suppliers WHERE id = sup), 0);
  PERFORM pg_temp.eq('P3 stock', pg_temp.stock(p1), v);
  ok := ok || ('P3 later payment refused ("' || m || '"); after delete_supplier_payment: deleted, supplier 0, stock back');

  -- P4
  PERFORM public.process_purchase(k || 'PUR4', p2, 10, 4000, sup, 'CREDIT', '2026-11-23', NULL, u::text, NULL, t);
  UPDATE public.product_batches SET qty_remaining = qty_remaining - 3 WHERE purchase_id = k || 'PUR4';
  v := pg_temp.stock(p2);
  m := pg_temp.refused('P4', format('SELECT public.delete_purchase(%L::uuid, %L)', t, k || 'PUR4'), 'PURCHASE_GOODS_USED');
  PERFORM pg_temp.eq('P4 stock unchanged', pg_temp.stock(p2), v);
  PERFORM pg_temp.eq('P4 balance unchanged', (SELECT balance FROM public.suppliers WHERE id = sup), 4000);
  UPDATE public.product_batches SET qty_remaining = qty_remaining + 3 WHERE purchase_id = k || 'PUR4';
  ok := ok || ('P4 goods used refused: "' || m || '"');

  -- P5
  PERFORM public.process_purchase_return(k || 'PR5', t, k || 'PUR4', NULL, 'ed supplier', p2, 'ed oil', 1, 400, 400, 'test', DATE '2026-11-24');
  m := pg_temp.refused('P5', format('SELECT public.delete_purchase(%L::uuid, %L)', t, k || 'PUR4'), 'PURCHASE_HAS_RETURN');
  ok := ok || ('P5 purchase return refused: "' || m || '"');

  -- P6
  v := (SELECT balance FROM public.suppliers WHERE id = sup);
  PERFORM public.process_purchase(k || 'PUR6', p1, 2, 200, sup, 'CASH', '2026-11-25', NULL, u::text, NULL, t);
  PERFORM pg_temp.eq('P6 cash out', (SELECT sum(amount) FROM public.account_transactions WHERE ref_id = k || 'PUR6' AND direction = 'OUT'), 200);
  r := public.delete_purchase(t, k || 'PUR6');
  PERFORM pg_temp.eq('P6 cash rows', (SELECT count(*) FROM public.account_transactions WHERE ref_id = k || 'PUR6'), 0);
  PERFORM pg_temp.eq('P6 balance untouched', (SELECT balance FROM public.suppliers WHERE id = sup), v);
  PERFORM pg_temp.eq('P6 GL left', pg_temp.gl_left(k || 'PUR6'), 0);
  ok := ok || 'P6 paid-now 200: cash OUT removed, supplier balance untouched, GL nets 0'::text;

  -- P7
  v := pg_temp.stock(p1); v2 := pg_temp.stock(p2);
  SELECT balance INTO ts_bal FROM public.suppliers WHERE id = sup;
  PERFORM public.process_purchase(k || 'PUR7A', p1, 3, 300, sup, 'CREDIT', '2026-11-26', NULL, u::text, NULL, t);
  PERFORM public.process_purchase(k || 'PUR7B', p2, 4, 1600, sup, 'CREDIT', '2026-11-26', NULL, u::text, NULL, t);
  UPDATE public.purchases SET bill_id = k || 'BILL7' WHERE id IN (k || 'PUR7A', k || 'PUR7B');
  r := public.delete_purchase(t, k || 'PUR7B');
  PERFORM pg_temp.eq('P7 lines', (r->>'deleted_lines')::numeric, 2);
  PERFORM pg_temp.eq('P7 atta', pg_temp.stock(p1), v);
  PERFORM pg_temp.eq('P7 oil', pg_temp.stock(p2), v2);
  PERFORM pg_temp.eq('P7 balance', (SELECT balance FROM public.suppliers WHERE id = sup), ts_bal);
  ok := ok || 'P7 two-line bill: one call deletes both lines, stock 3 + 4 out, supplier back by 1900'::text;

  -- P8
  PERFORM pg_temp.as_user(u_sales);
  m := pg_temp.refused('P8', format('SELECT public.delete_purchase(%L::uuid, %L)', t, k || 'PUR4'), 'BILL_DELETE_NOT_ALLOWED');
  PERFORM pg_temp.as_user(u);
  ok := ok || ('P8 SALES user refused: "' || m || '"');

  -- P9
  r := public.delete_purchase(t, '__phone_probe__');
  PERFORM pg_temp.is_true('P9 not found', (r->>'not_found')::boolean);
  PERFORM pg_temp.eq('P9 lines', (r->>'deleted_lines')::numeric, 0);
  ok := ok || 'P9 unknown id: not_found, nothing written'::text;

  -- GL: every journal of the shop balances.
  PERFORM pg_temp.eq('GL balances',
    (SELECT COALESCE(sum(abs(d)), 0) FROM (
       SELECT sum(COALESCE(l.debit, 0) - COALESCE(l.credit, 0)) d
         FROM public.gl_journals g JOIN public.gl_lines l ON l.journal_id = g.id
        WHERE g.tenant_id = t GROUP BY g.id) x), 0);
  ok := ok || 'GL: every journal of the test shop balances'::text;

  RAISE EXCEPTION 'ALL OK (rolled back)%', E'\n  ' || array_to_string(ok, E'\n  ');
END $t$;
