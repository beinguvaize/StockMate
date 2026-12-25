-- ==============================================================
-- No money on a voided or deleted bill (20270240)
-- ==============================================================
-- One DO block ending in RAISE EXCEPTION: always rolls back. DEV only.
-- Works with and without 20270223-20270237. Figures are made up.
--   a  settle_sale_payment on a voided / deleted bill (walk-in, client cash,
--      client credit; with and without an op id): refused, sent three times,
--      whole shop unchanged, op id not claimed
--   b  the same op id after the bill is restored: recorded once
--   c  `recorded`, paid and left on every live route, each sent three times
--   d  two payments on one walk-in bill: each resend answers its own figure;
--      a payment above what is owed records only what was owed
--   e  a payment that landed before the void / delete: its resend is a duplicate
--   f  returns: voided / deleted refused; a resend of a recorded one is quiet
--   g  the others on a dead bill: settle_client_payment (p_bills),
--      confirm_upi_sale, reverse_sale_collection, edit_sale (from 20270234)
--   h  grants, search_path and one overload each, as before

CREATE OR REPLACE FUNCTION pg_temp.eqt(p_label text, p_got text, p_want text) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  IF p_got IS DISTINCT FROM p_want THEN
    RAISE EXCEPTION 'FAIL %: got % want %', p_label, p_got, p_want;
  END IF;
END $$;

-- Everything of the shop a payment or a return can move, and its op claims.
CREATE OR REPLACE FUNCTION pg_temp.fp(p_tenant uuid) RETURNS text
LANGUAGE sql AS $$
  SELECT md5(concat_ws(' || ',
    (SELECT string_agg(to_jsonb(s)::text, ',' ORDER BY id) FROM public.sales s WHERE tenant_id = p_tenant),
    (SELECT string_agg(to_jsonb(s)::text, ',' ORDER BY id) FROM public.invoices s WHERE tenant_id = p_tenant),
    (SELECT string_agg(to_jsonb(s)::text, ',' ORDER BY id) FROM public.account_transactions s WHERE tenant_id = p_tenant),
    (SELECT string_agg(to_jsonb(s)::text, ',' ORDER BY id) FROM public.client_payments s WHERE tenant_id = p_tenant),
    (SELECT string_agg(to_jsonb(s)::text, ',' ORDER BY id) FROM public.clients s WHERE tenant_id = p_tenant),
    (SELECT string_agg(to_jsonb(s)::text, ',' ORDER BY id) FROM public.sales_returns s WHERE tenant_id = p_tenant),
    (SELECT string_agg(to_jsonb(s)::text, ',' ORDER BY id) FROM public.products s WHERE tenant_id = p_tenant),
    (SELECT string_agg(to_jsonb(s)::text, ',' ORDER BY id) FROM public.movement_log s WHERE tenant_id = p_tenant),
    (SELECT string_agg(to_jsonb(s)::text, ',' ORDER BY fn, op_id) FROM public.processed_ops s WHERE tenant_id = p_tenant)))
$$;

-- One call: 'ok <answer>' or 'NO <hint> <message>'.
CREATE OR REPLACE FUNCTION pg_temp.call(p_sql text) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE v text; v_msg text; v_hint text;
BEGIN
  EXECUTE p_sql INTO v;
  RETURN 'ok ' || COALESCE(v, '');
EXCEPTION WHEN OTHERS THEN
  GET STACKED DIAGNOSTICS v_msg = MESSAGE_TEXT, v_hint = PG_EXCEPTION_HINT;
  RETURN 'NO ' || COALESCE(NULLIF(v_hint, ''), '-') || ' ' || v_msg;
END $$;

-- settle_sale_payment, its answer in short. Every call of this test runs in
-- one transaction, so now() never moves: the claim and the cash book row a
-- call wrote are moved together to a time of their own, as two calls have.
CREATE OR REPLACE FUNCTION pg_temp.pay(p_id text, p_amt numeric, p_t uuid, p_op text) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE v text; j jsonb; w timestamptz := clock_timestamp() + interval '1 day';
BEGIN
  v := pg_temp.call(format('SELECT public.settle_sale_payment(%L, %L::numeric, %L::uuid, ''UPI'', ''2026-12-12'', %L)', p_id, p_amt, p_t, p_op));
  UPDATE public.processed_ops SET claimed_at = w WHERE tenant_id = p_t AND claimed_at = now();
  UPDATE public.account_transactions SET created_at = w WHERE tenant_id = p_t AND created_at = now() AND note = 'Collection on sale';
  IF v LIKE 'NO %' THEN RETURN v; END IF;
  j := substr(v, 4)::jsonb;
  RETURN format('recorded %s paid %s left %s %s%s%s', COALESCE(j->>'recorded', CASE WHEN j ? 'recorded' THEN 'null' ELSE 'MISSING' END),
    j->>'paid_amount', j->>'outstanding', j->>'status', CASE WHEN j->>'payment_id' IS NOT NULL THEN ' receipt' ELSE '' END,
    CASE WHEN (j->>'duplicate')::boolean THEN ' dup' ELSE '' END);
END $$;

-- A new bill of 1000 (two of a product, 500 each).
CREATE OR REPLACE FUNCTION pg_temp.bill(p_id text, p_client text, p_method text, p_paid numeric, p_prod text, p_u uuid, p_t uuid) RETURNS text
LANGUAGE plpgsql AS $$
BEGIN
  PERFORM public.process_sale(p_id => p_id, p_shop_id => p_client,
    p_items => jsonb_build_array(jsonb_build_object('id', p_prod, 'name', 'thing', 'quantity', 2, 'price', 500)),
    p_total_amount => 1000, p_payment_method => p_method,
    p_payment_status => CASE WHEN p_paid >= 1000 THEN 'PAID' WHEN p_paid > 0 THEN 'PARTIAL' ELSE 'UNPAID' END,
    p_date => '2026-12-10', p_user_id => p_u, p_tenant_id => p_t, p_paid_amount => p_paid);
  RETURN p_id;
END $$;

-- 'voided' (void_sale), 'deleted' (delete_sale), 'removed' (deleted_at only,
-- as a plain delete of the row leaves it).
CREATE OR REPLACE FUNCTION pg_temp.kill(p_id text, p_how text, p_u uuid, p_t uuid) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  IF p_how = 'voided' THEN PERFORM public.void_sale(p_id, 'test', p_u);
  ELSIF p_how = 'deleted' THEN PERFORM public.delete_sale(p_id, p_t, p_u);
  ELSE UPDATE public.sales SET deleted_at = now() WHERE id = p_id AND tenant_id = p_t;
  END IF;
END $$;

DO $t$
DECLARE
  tag text := substr(md5(random()::text), 1, 6);
  t uuid := gen_random_uuid(); u uuid := gen_random_uuid(); k text; ok text[] := '{}';
  q record; r record; how text; id text; f0 text; got text; n int := 0; want text;
BEGIN
  k := 'DB' || tag || '-';
  INSERT INTO public.tenants (id, name, slug) VALUES (t, 'dead bill test ' || tag, 'db-test-' || tag);
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (u::text, 'test owner', t, ARRAY['OWNER']);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', u, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', u::text, true);
  INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance, is_default) VALUES (k || 'CASH', t, 'Cash', 'CASH', 0, true);
  INSERT INTO public.clients (id, tenant_id, name) VALUES (k || 'C', t, 'client');
  INSERT INTO public.products (id, tenant_id, name, "costPrice", "sellingPrice") VALUES (k || 'P', t, 'thing', 300, 500);

  -- a, b
  FOREACH how IN ARRAY ARRAY['voided', 'deleted', 'removed'] LOOP
    want := CASE how WHEN 'voided'
      THEN 'NO BILL_VOIDED This bill is cancelled, so a payment cannot be recorded on it. Restore the bill first.'
      ELSE 'NO BILL_DELETED This bill was deleted, so a payment cannot be recorded on it.' END;
    FOR q IN SELECT * FROM (VALUES ('walk-in cash', 'CASH', false), ('walk-in credit', 'CREDIT', false),
                                   ('client cash', 'CASH', true), ('client credit', 'CREDIT', true)) v(what, method, cl) LOOP
      n := n + 1; id := k || 'A' || n;
      PERFORM pg_temp.bill(id, CASE WHEN q.cl THEN k || 'C' END, q.method, 0, k || 'P', u, t);
      PERFORM pg_temp.kill(id, how, u, t);
      f0 := pg_temp.fp(t);
      FOR i IN 1..3 LOOP
        PERFORM pg_temp.eqt('a ' || how || ' ' || q.what, pg_temp.pay(id, 600, t, id || '-op'), want);
        PERFORM pg_temp.eqt('a no op id ' || how || ' ' || q.what, pg_temp.pay(id, 600, t, NULL), want);
        PERFORM pg_temp.eqt('a unchanged ' || how || ' ' || q.what, pg_temp.fp(t), f0);
      END LOOP;
      -- Before 20270228 unvoid_sale(0) brings a bill back PAID with nothing
      -- paid, and a client's settled bill takes no receipt: not this rule.
      IF how = 'voided' AND (NOT q.cl OR (SELECT prosrc LIKE '%20270228%' FROM pg_proc WHERE oid = 'public.unvoid_sale'::regproc)) THEN
        PERFORM public.unvoid_sale(id, 0, u);
        got := pg_temp.pay(id, 600, t, id || '-op');
        IF got NOT LIKE 'recorded 600%' THEN RAISE EXCEPTION 'FAIL b %: %', q.what, got; END IF;
      END IF;
    END LOOP;
  END LOOP;
  ok := ok || 'a: payment on a voided / deleted / removed bill refused x3 (walk-in and client, cash and credit, with and without op id); shop and op ids unchanged'::text;
  ok := ok || 'b: restored, the same op id records the 600'::text;

  -- c, d
  FOR q IN SELECT * FROM (VALUES
    ('walk-in cash',   'CASH',   false, 'recorded 300.00 paid 300.00 left 700.00 PARTIAL', 'recorded 300.00 paid 300.00 left 700.00 PARTIAL dup',
                       'recorded 700.00 paid 1000.00 left 0.00 PAID', 'recorded 700.00 paid 1000.00 left 0.00 PAID dup', 'recorded 300.00 paid 1000.00 left 0.00 PAID dup'),
    ('walk-in credit', 'CREDIT', false, 'recorded 300.00 paid 300.00 left 700.00 PARTIAL', 'recorded null paid 300.00 left 700.00 PARTIAL dup',
                       'recorded 700.00 paid 1000.00 left 0.00 PAID', 'recorded null paid 1000.00 left 0.00 PAID dup', 'recorded null paid 1000.00 left 0.00 PAID dup'),
    ('client cash',    'CASH',   true,  'recorded 300.00 paid 300.00 left 700.00 PARTIAL receipt', 'recorded 300.00 paid 300.00 left 700.00 PARTIAL receipt dup',
                       'recorded 700.00 paid 1000.00 left 0.00 PAID receipt', 'recorded 700.00 paid 1000.00 left 0.00 PAID receipt dup', 'recorded 300.00 paid 1000.00 left 0.00 PAID receipt dup'),
    ('client credit',  'CREDIT', true,  'recorded 300.00 paid 300.00 left 700.00 PARTIAL receipt', 'recorded 300.00 paid 300.00 left 700.00 PARTIAL receipt dup',
                       'recorded 700.00 paid 1000.00 left 0.00 PAID receipt', 'recorded 700.00 paid 1000.00 left 0.00 PAID receipt dup', 'recorded 300.00 paid 1000.00 left 0.00 PAID receipt dup')
  ) v(what, method, cl, w1, w1d, w2, w2d, w1late) LOOP
    n := n + 1; id := k || 'C' || n;
    IF q.cl THEN INSERT INTO public.clients (id, tenant_id, name) VALUES (id || 'c', t, 'client ' || n); END IF;
    PERFORM pg_temp.bill(id, CASE WHEN q.cl THEN id || 'c' END, q.method, 0, k || 'P', u, t);
    PERFORM pg_temp.eqt('c 1 ' || q.what, pg_temp.pay(id, 300, t, id || '-1'), q.w1);
    f0 := pg_temp.fp(t);
    FOR i IN 2..3 LOOP PERFORM pg_temp.eqt('c 1 resend ' || q.what, pg_temp.pay(id, 300, t, id || '-1'), q.w1d); END LOOP;
    PERFORM pg_temp.eqt('c 1 resend wrote nothing ' || q.what, pg_temp.fp(t), f0);
    PERFORM pg_temp.eqt('d 2 ' || q.what, pg_temp.pay(id, 900, t, id || '-2'), q.w2);
    f0 := pg_temp.fp(t);
    FOR i IN 2..3 LOOP PERFORM pg_temp.eqt('d 2 resend ' || q.what, pg_temp.pay(id, 900, t, id || '-2'), q.w2d); END LOOP;
    PERFORM pg_temp.eqt('d 1 late resend ' || q.what, pg_temp.pay(id, 300, t, id || '-1'), q.w1late);
    PERFORM pg_temp.eqt('d resends wrote nothing ' || q.what, pg_temp.fp(t), f0);
    ok := ok || format('c/d %s: %s; resend: %s; then 900: %s', q.what, q.w1, q.w1d, q.w2);
  END LOOP;

  -- e
  FOREACH how IN ARRAY ARRAY['voided', 'deleted'] LOOP
    FOREACH id IN ARRAY ARRAY[k || 'EW' || how, k || 'EC' || how] LOOP
      PERFORM pg_temp.bill(id, CASE WHEN id LIKE k || 'EC%' THEN k || 'C' END, 'CASH', 0, k || 'P', u, t);
      PERFORM pg_temp.pay(id, 300, t, id || '-1');
      PERFORM pg_temp.kill(id, how, u, t);
      f0 := pg_temp.fp(t);
      FOR i IN 1..3 LOOP
        got := pg_temp.pay(id, 300, t, id || '-1');
        IF got NOT LIKE '% dup' OR got LIKE '%MISSING%' OR (how = 'voided' AND got NOT LIKE 'recorded 300.00 %')
           OR (id LIKE k || 'EC%' AND got NOT LIKE 'recorded 300.00 % receipt dup') THEN
          RAISE EXCEPTION 'FAIL e % %: %', how, id, got;
        END IF;
        PERFORM pg_temp.eqt('e unchanged ' || how, pg_temp.fp(t), f0);
      END LOOP;
      IF pg_temp.pay(id, 300, t, id || '-2') NOT LIKE 'NO BILL_%' THEN RAISE EXCEPTION 'FAIL e new payment % %', how, id; END IF;
      ok := ok || format('e %s %s: resend of an earlier payment: %s; a new one refused', CASE WHEN id LIKE k || 'EC%' THEN 'client' ELSE 'walk-in' END, how, got);
    END LOOP;
  END LOOP;

  -- f
  id := k || 'F'; PERFORM pg_temp.bill(id, NULL, 'CASH', 1000, k || 'P', u, t);
  PERFORM pg_temp.eqt('f live', pg_temp.call(format('SELECT public.process_sales_return(%L, %L::uuid, %L, NULL, %L, ''x'', %L::jsonb, 500, ''test'', ''2026-12-12'')::text', id || '-R', t, id, k || 'C', jsonb_build_array(jsonb_build_object('id', k || 'P', 'name', 'thing', 'quantity', 1, 'price', 500)))), 'ok ');
  PERFORM pg_temp.kill(id, 'removed', u, t);
  f0 := pg_temp.fp(t);
  PERFORM pg_temp.eqt('f resend', pg_temp.call(format('SELECT public.process_sales_return(%L, %L::uuid, %L, NULL, %L, ''x'', %L::jsonb, 500, ''test'', ''2026-12-12'')::text', id || '-R', t, id, k || 'C', jsonb_build_array(jsonb_build_object('id', k || 'P', 'name', 'thing', 'quantity', 1, 'price', 500)))), 'ok ');
  PERFORM pg_temp.eqt('f resend unchanged', pg_temp.fp(t), f0);
  ok := ok || 'f: a live bill''s return is recorded; its resend after the bill was deleted is quiet'::text;

  -- g
  FOREACH how IN ARRAY ARRAY['voided', 'deleted', 'removed'] LOOP
    id := k || 'G' || how; PERFORM pg_temp.bill(id, k || 'C', 'UPI', 0, k || 'P', u, t);
    PERFORM pg_temp.kill(id, how, u, t);
    f0 := pg_temp.fp(t);
    FOR r IN SELECT * FROM (VALUES
      ('settle_client_payment', format('SELECT public.settle_client_payment(%L, %L::uuid, %L, 100, ''2026-12-12'', ''CASH'', NULL, NULL, ARRAY[%L])::text', id || '-CP', t, k || 'C', id)),
      ('process_sales_return', format('SELECT public.process_sales_return(%L, %L::uuid, %L, NULL, %L, ''x'', %L::jsonb, 500, ''test'', ''2026-12-12'')::text', id || '-R', t, id, k || 'C', jsonb_build_array(jsonb_build_object('id', k || 'P', 'name', 'thing', 'quantity', 1, 'price', 500)))),
      ('confirm_upi_sale', format('SELECT public.confirm_upi_sale(%L)::text', id)),
      ('reverse_sale_collection', format('SELECT public.reverse_sale_collection(%L, NULL, 100, ''test'', %L)::text', id, id || '-RV')),
      ('edit_sale', format('SELECT public.edit_sale(p_id => %L, p_items => ''[]''::jsonb, p_total_amount => 1000, p_payment_method => ''UPI'', p_payment_status => ''PAID'', p_paid_amount => 1000, p_date => ''2026-12-10'', p_shop_id => %L, p_user_id => %L::uuid, p_tenant_id => %L::uuid)::text', id, k || 'C', u, t))
    ) v(fn, sql) LOOP
      CONTINUE WHEN NOT EXISTS (SELECT 1 FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = r.fn);
      CONTINUE WHEN r.fn = 'edit_sale' AND (SELECT prosrc NOT LIKE '%20270234%' FROM pg_proc WHERE oid = 'public.edit_sale'::regproc);
      FOR i IN 1..3 LOOP
        got := pg_temp.call(r.sql);
        IF got NOT LIKE 'NO %' OR got ~* 'does not exist|not found|null value' THEN RAISE EXCEPTION 'FAIL g % %: %', how, r.fn, got; END IF;
        IF r.fn = 'process_sales_return' THEN
          PERFORM pg_temp.eqt('g return ' || how, got, CASE how WHEN 'voided'
            THEN 'NO BILL_IS_VOIDED This bill is voided. Unvoid it first, then record or undo its return.'
            ELSE 'NO BILL_DELETED This bill was deleted, so a return cannot be recorded on it.' END);
        END IF;
        PERFORM pg_temp.eqt('g unchanged ' || how || ' ' || r.fn, pg_temp.fp(t), f0);
      END LOOP;
      ok := ok || format('g %s, %s: %s', r.fn, how, got);
    END LOOP;
  END LOOP;

  -- h
  FOR r IN SELECT p.oid, p.proname, count(*) OVER (PARTITION BY p.proname) AS c, p.prosecdef, p.proconfig::text AS cfg
             FROM pg_proc p WHERE p.pronamespace = 'public'::regnamespace AND p.proname IN ('settle_sale_payment', 'process_sales_return') LOOP
    PERFORM pg_temp.eqt('h ' || r.proname, format('%s %s %s anon %s user %s', r.c, r.prosecdef, r.cfg,
      has_function_privilege('anon', r.oid, 'EXECUTE'), has_function_privilege('authenticated', r.oid, 'EXECUTE')),
      '1 t {search_path=public} anon f user t');
  END LOOP;
  ok := ok || 'h: one overload each, SECURITY DEFINER, search_path public, users yes, anon no'::text;

  RAISE EXCEPTION 'ALL OK (rolled back): %', array_to_string(ok, E'\n  ');
END
$t$;
