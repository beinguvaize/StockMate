-- ==============================================================
-- "Plan ended" lock (20270210)
-- ==============================================================
-- One DO block ending in RAISE EXCEPTION: always rolls back (the switch is
-- turned on INSIDE this transaction only). A pass ends with 'ALL OK'.
-- Fresh ids every run. DEV only.
--
-- PostgREST is simulated with the settings it sets per request:
-- request.path ('rpc/<fn>' or '<table>'), request.headers, request.jwt.claims.
-- Bills go through the real process_sale as the shop's own owner (the caller
-- check of 20270209 allows that).
--
--   a  switch OFF: an ended shop behaves exactly as 20270207 (bill taken,
--      nothing flagged, Free, not locked)
--   b  state: ACTIVE / GRACE / ENDED for trial and paid shops
--   c  ended + live (x-bill-online, till online, direct invoice POST,
--      x-live-write): refused PLAN_ENDED / PLAN-03, nothing saved
--   d  ended + not provably live (queued replay, till offline): accepted and
--      flagged once (ENTRY, PLAN_ENDED), not its ledger/stock rows
--   e  open: collections (settle_* RPCs), writes reached through a non-entry
--      table, cron/SQL (no request), service role, restore, platform admin
--   f  exempt shop and a shop in grace are not locked
--   g  logins: a new active login refused, an inactive one allowed
--   h  what the apps read: get_plan_usage, effective plan, plan_seat_status
--   i  renewing (what grant_paid_plan writes) unlocks at once; the lock has
--      no trigger on tenants or billing tables, so paying cannot be blocked
--   j  grants: nothing new is callable by anon / authenticated
--   k  L1: entry and derived tables reached directly (inventory_balances,
--      product_batches, sale_items, appointments): refused live, else flagged
--   l  resync_purchase_batch is not open: its stock rows are flagged
--   m  cron recurring invoices: none for a locked shop, one SKIPPED row per
--      template per day; an active shop still gets its invoice
--   n  L5 states: case/space, TRIAL with no end, unknown status, never-paid
--      FREE and the plan_ended_lock_includes_free switch
--   o  L6: e-way / delivery / collection on an existing invoice and estimate
--      Mark sent are paperwork (allowed, not flagged); a real change is not
--   p  L2: only "1" or "true" is live
--   q  L6: one flag per entry per day; get_plan_usage counts entries
--   r  the open marker: honoured only for the RPC PostgREST is serving (the
--      same open function called under another RPC is refused when live)
--   s  N1 deletes: soft delete no longer skips the lock (refused live,
--      flagged otherwise); no early BEFORE trigger may rewrite a write ahead
--      of the guard (query)
--   t  N2 recurring after renewal: one invoice, next_run past today; a
--      never-locked template keeps its catch-up
--   u  N3 an open RPC calling another open RPC stays open (outermost wins)
--   v  N4 ids holding ':' counted right; a restore note is not an entry
--   w  N5a a DRAFT invoice issued while locked is an entry
--   x  N5b restore allowed and noted (see e); N5c TRIAL with a future paid
--      period is paid-active

CREATE OR REPLACE FUNCTION pg_temp.eqt(p_label text, p_got text, p_want text) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  IF p_got IS DISTINCT FROM p_want THEN
    RAISE EXCEPTION 'FAIL %: got % want %', p_label, p_got, p_want;
  END IF;
END $$;

CREATE OR REPLACE FUNCTION pg_temp.as_user(p_user uuid) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('sub', p_user, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', p_user::text, true);
  PERFORM set_config('request.jwt.claim.role', 'authenticated', true);
END $$;

CREATE OR REPLACE FUNCTION pg_temp.req(p_path text, p_headers text) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.path', COALESCE(p_path, ''), true);
  PERFORM set_config('request.headers', COALESCE(p_headers, '{}'), true);
  -- each simulated request is its own transaction for the guard's caches
  PERFORM public.plan_lock_cache_clear();
  PERFORM set_config('app.plan_lock_open', '', true);
END $$;

-- process_sale as the given owner; the refusal 'SQLSTATE message', or NULL.
CREATE OR REPLACE FUNCTION pg_temp.try_sell(p_id text, p_tenant uuid, p_user uuid, p_source text) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE v_msg text; v_state text;
BEGIN
  PERFORM public.process_sale(
    p_id => p_id, p_shop_id => NULL, p_items => '[]'::jsonb, p_total_amount => 10,
    p_payment_method => 'CASH', p_payment_status => 'PAID',
    p_date => to_char(now() AT TIME ZONE 'Asia/Kolkata', 'YYYY-MM-DD'),
    p_user_id => p_user, p_tenant_id => p_tenant, p_source_app => p_source, p_paid_amount => 10);
  RETURN NULL;
EXCEPTION WHEN others THEN
  GET STACKED DIAGNOSTICS v_msg = MESSAGE_TEXT, v_state = RETURNED_SQLSTATE;
  RETURN v_state || ' ' || v_msg;
END $$;

-- A direct row write; the refusal or NULL.
CREATE OR REPLACE FUNCTION pg_temp.try_sql(p_sql text) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE v_msg text; v_state text;
BEGIN
  EXECUTE p_sql;
  RETURN NULL;
EXCEPTION WHEN others THEN
  GET STACKED DIAGNOSTICS v_msg = MESSAGE_TEXT, v_state = RETURNED_SQLSTATE;
  RETURN v_state || ' ' || v_msg;
END $$;

CREATE OR REPLACE FUNCTION pg_temp.refused(p_label text, p_r text) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  IF p_r IS NULL OR p_r NOT LIKE '23514 PLAN_ENDED:%' THEN
    RAISE EXCEPTION 'FAIL % should be refused PLAN_ENDED, got %', p_label, p_r;
  END IF;
END $$;

DO $t$
DECLARE
  tag text := substr(md5(gen_random_uuid()::text), 1, 8);
  k   text;
  tE  uuid := gen_random_uuid();  uE  uuid := gen_random_uuid();   -- trial ended
  tG  uuid := gen_random_uuid();  uG  uuid := gen_random_uuid();   -- trial in grace
  tP  uuid := gen_random_uuid();  uP  uuid := gen_random_uuid();   -- paid, ended
  tQ  uuid := gen_random_uuid();                                  -- paid, in grace
  tA  uuid := gen_random_uuid();                                  -- paid, active
  tX  uuid := gen_random_uuid();  uX  uuid := gen_random_uuid();   -- trial ended, exempt
  uGA uuid := gen_random_uuid();
  r   text;
  j   jsonb;
  n   int;
  ok  text[] := ARRAY[]::text[];
  sale_cols text := '(id, tenant_id, date, "totalAmount", "paidAmount", "paymentMethod", "paymentStatus", items)';
BEGIN
  k := 'PLK' || tag || '-';
  INSERT INTO public.tenants (id, name, slug, plan, status, trial_end_date) VALUES
    (tE, 'pk ended trial ' || tag, 'pk-e-' || tag, 'GROWTH', 'TRIAL', now() - interval '60 days'),
    (tG, 'pk grace trial ' || tag, 'pk-g-' || tag, 'GROWTH', 'TRIAL', now() - interval '2 days'),
    (tX, 'pk exempt ' || tag, 'pk-x-' || tag, 'GROWTH', 'TRIAL', now() - interval '60 days');
  INSERT INTO public.tenants (id, name, slug, plan, status, plan_paid_until) VALUES
    (tP, 'pk ended paid ' || tag, 'pk-p-' || tag, 'PRO', 'ACTIVE', now() - interval '60 days'),
    (tQ, 'pk grace paid ' || tag, 'pk-q-' || tag, 'GROWTH', 'ACTIVE', now() - interval '1 hour'),
    (tA, 'pk active paid ' || tag, 'pk-a-' || tag, 'GROWTH', 'ACTIVE', now() + interval '20 days');
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES
    (uE::text, 'pk e owner', tE, ARRAY['OWNER']), (uG::text, 'pk g owner', tG, ARRAY['OWNER']),
    (uP::text, 'pk p owner', tP, ARRAY['OWNER']), (uX::text, 'pk x owner', tX, ARRAY['OWNER']);
  INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance, is_default) VALUES
    (k || 'CE', tE, 'Cash', 'CASH', 0, true), (k || 'CG', tG, 'Cash', 'CASH', 0, true),
    (k || 'CP', tP, 'Cash', 'CASH', 0, true), (k || 'CX', tX, 'Cash', 'CASH', 0, true);

  -- a. switch OFF (as shipped): exactly 20270207
  PERFORM pg_temp.eqt('a switch off by default',
    (SELECT enabled::text FROM public._platform_switches WHERE key = 'plan_ended_lock'), 'false');
  PERFORM pg_temp.as_user(uE);
  PERFORM pg_temp.req('rpc/process_sale', '{"x-bill-online":"1"}');
  r := pg_temp.try_sell(k || 'A1', tE, uE, 'MOBILE');
  PERFORM pg_temp.eqt('a ended shop bill taken with switch off', r, NULL);
  PERFORM pg_temp.eqt('a not locked', public.shop_plan_locked(tE)::text, 'false');
  PERFORM pg_temp.eqt('a effective plan unchanged', public.effective_plan_of(tE), 'FREE');
  PERFORM pg_temp.eqt('a seat status not locked', public.plan_seat_status(tE)->>'locked', 'false');
  j := public.get_plan_usage();
  PERFORM pg_temp.eqt('a usage not locked', j->>'locked', 'false');
  PERFORM pg_temp.eqt('a usage Free not enforced, no left', j->>'bills_left', NULL);
  PERFORM pg_temp.eqt('a nothing flagged',
    (SELECT count(*)::text FROM public.plan_limit_overages WHERE tenant_id = tE), '0');
  ok := ok || 'a: switch off: ended shop bills online, not locked, plan FREE, nothing flagged'::text;

  -- switch ON, inside this transaction only
  UPDATE public._platform_switches SET enabled = true WHERE key = 'plan_ended_lock';
  INSERT INTO public._plan_lock_exempt (tenant_id, reason) VALUES (tX, 'plan lock test');

  -- b. state
  PERFORM pg_temp.eqt('b trial ended', public.plan_state_of(tE)->>'state', 'ENDED');
  PERFORM pg_temp.eqt('b trial grace', public.plan_state_of(tG)->>'state', 'GRACE');
  PERFORM pg_temp.eqt('b paid ended', public.plan_state_of(tP)->>'state', 'ENDED');
  PERFORM pg_temp.eqt('b paid grace', public.plan_state_of(tQ)->>'state', 'GRACE');
  PERFORM pg_temp.eqt('b paid active', public.plan_state_of(tA)->>'state', 'ACTIVE');
  PERFORM pg_temp.eqt('b kinds', (public.plan_state_of(tE)->>'kind') || '/' || (public.plan_state_of(tP)->>'kind'), 'TRIAL/PAID');
  PERFORM pg_temp.eqt('b last plan', (public.plan_state_of(tE)->>'last_plan') || '/' || (public.plan_state_of(tP)->>'last_plan'), 'GROWTH/PRO');
  PERFORM pg_temp.eqt('b locked', public.shop_plan_locked(tE)::text || public.shop_plan_locked(tP)::text
    || public.shop_plan_locked(tG)::text || public.shop_plan_locked(tQ)::text || public.shop_plan_locked(tA)::text
    || public.shop_plan_locked(tX)::text, 'truetruefalsefalsefalsefalse');
  ok := ok || 'b: trial/paid ENDED, GRACE, ACTIVE; exempt and grace not locked'::text;

  -- c. live writes refused
  PERFORM pg_temp.as_user(uE);
  PERFORM pg_temp.req('rpc/process_sale', '{"x-bill-online":"1"}');
  r := pg_temp.try_sell(k || 'C1', tE, uE, 'MOBILE');
  PERFORM pg_temp.refused('c phone live bill', r);
  PERFORM pg_temp.eqt('c not saved', (SELECT count(*)::text FROM public.sales WHERE id = k || 'C1'), '0');
  PERFORM pg_temp.req('rpc/till_process_sale', '{}');
  r := pg_temp.try_sell(k || 'C2', tE, uE, 'TILL');
  PERFORM pg_temp.refused('c till online', r);
  PERFORM pg_temp.req('invoices', '{}');
  r := pg_temp.try_sql(format('INSERT INTO public.invoices (id, tenant_id, invoice_number, invoice_date) VALUES (%L, %L, %L, %L)',
                              k || 'C3', tE, 'PK-' || tag, to_char(now(), 'YYYY-MM-DD')));
  PERFORM pg_temp.refused('c direct invoice POST', r);
  PERFORM pg_temp.req('products', '{"x-live-write":"1"}');
  r := pg_temp.try_sql(format('INSERT INTO public.products (id, tenant_id, name) VALUES (%L, %L, %L)', k || 'C4', tE, 'pk product'));
  PERFORM pg_temp.refused('c product add (x-live-write)', r);
  PERFORM pg_temp.as_user(uP);
  PERFORM pg_temp.req('rpc/process_sale', '{"x-bill-online":"1"}');
  r := pg_temp.try_sell(k || 'C5', tP, uP, 'WEB');
  PERFORM pg_temp.as_user(uE);
  PERFORM pg_temp.refused('c lapsed paid shop live bill', r);
  ok := ok || ('c: refused live: phone bill, till online, invoice POST, product add, lapsed paid shop: ' || left(r, 70))::text;

  -- d. not provably live: accepted, flagged once
  PERFORM pg_temp.req('rpc/process_sale', '{}');
  r := pg_temp.try_sell(k || 'D1', tE, uE, 'MOBILE');
  PERFORM pg_temp.eqt('d queued replay taken', r, NULL);
  PERFORM pg_temp.req('rpc/till_process_sale', '{"x-bill-online":"1"}');
  PERFORM set_config('app.till_offline_accept', k || 'D2', true);
  r := pg_temp.try_sell(k || 'D2', tE, uE, 'TILL');
  PERFORM set_config('app.till_offline_accept', '', true);
  PERFORM pg_temp.eqt('d till offline taken (marker beats header)', r, NULL);
  PERFORM pg_temp.eqt('d flags',
    (SELECT string_agg(doc_kind || ':' || split_part(replace(doc_id, k, ''), ':', 1) || ':' || split_part(replace(doc_id, k, ''), ':', 2)
                       || ':' || source_app || ':' || reason, ',' ORDER BY doc_id)
       FROM public.plan_limit_overages WHERE tenant_id = tE),
    'ENTRY:sales:D1:INSERT rpc/process_sale:PLAN_ENDED,ENTRY:sales:D2:INSERT rpc/till_process_sale:PLAN_ENDED');
  ok := ok || 'd: queued replay + till offline accepted, one ENTRY/PLAN_ENDED flag each, no flags for their side rows'::text;

  -- e. open paths
  -- an open RPC, as its own body marks itself (see r for the real functions)
  PERFORM pg_temp.req('rpc/settle_client_payment', '{"x-bill-online":"1"}');
  PERFORM set_config('app.plan_lock_open', 'settle_client_payment', true);
  r := pg_temp.try_sql(format('UPDATE public.sales SET "paidAmount" = 10 WHERE id = %L', k || 'D1'));
  PERFORM pg_temp.eqt('e collection RPC may touch the bill', r, NULL);
  PERFORM set_config('app.restoring', 'on', true);
  INSERT INTO public.clients (id, tenant_id, name) VALUES (k || 'CL', tE, 'pk client');
  PERFORM set_config('app.restoring', '', true);
  -- a collection posted straight to client_payments (open table): the rows its
  -- triggers write on entry tables follow it (pg_trigger_depth() > 1)
  PERFORM pg_temp.req('client_payments', '{"x-live-write":"1"}');
  r := pg_temp.try_sql(format('INSERT INTO public.client_payments (id, tenant_id, client_id, amount, date, payment_method) VALUES (%L, %L, %L, 5, %L, %L)',
                              k || 'CP1', tE, k || 'CL', to_char(now(), 'YYYY-MM-DD'), 'CASH'));
  PERFORM pg_temp.eqt('e collection via client_payments (its triggers write clients / ledger)', r, NULL);
  PERFORM pg_temp.req('clients', '{"x-live-write":"1"}');
  r := pg_temp.try_sql(format('UPDATE public.clients SET name = %L WHERE id = %L', 'pk renamed', k || 'CL'));
  PERFORM pg_temp.refused('e customer edit live', r);
  -- cron / SQL: no request at all
  PERFORM pg_temp.req('', '{"x-bill-online":"1"}');
  r := pg_temp.try_sql(format('INSERT INTO public.sales ' || sale_cols || ' VALUES (%L, %L, %L, 10, 10, %L, %L, %L::jsonb)',
                              k || 'E1', tE, to_char(now(), 'YYYY-MM-DD'), 'CASH', 'PAID', '[]'));
  PERFORM pg_temp.eqt('e no request (cron)', r, NULL);
  -- service role
  PERFORM pg_temp.req('sales', '{"x-bill-online":"1"}');
  PERFORM set_config('request.jwt.claims', '{"role":"service_role"}', true);
  PERFORM set_config('request.jwt.claim.role', 'service_role', true);
  PERFORM set_config('request.jwt.claim.sub', '', true);
  r := pg_temp.try_sql(format('INSERT INTO public.sales ' || sale_cols || ' VALUES (%L, %L, %L, 10, 10, %L, %L, %L::jsonb)',
                              k || 'E2', tE, to_char(now(), 'YYYY-MM-DD'), 'CASH', 'PAID', '[]'));
  PERFORM pg_temp.eqt('e service role', r, NULL);
  -- restore
  PERFORM pg_temp.as_user(uE);
  PERFORM set_config('app.restoring', 'on', true);
  r := pg_temp.try_sql(format('INSERT INTO public.sales ' || sale_cols || ' VALUES (%L, %L, %L, 10, 10, %L, %L, %L::jsonb)',
                              k || 'E3', tE, to_char(now(), 'YYYY-MM-DD'), 'CASH', 'PAID', '[]'));
  PERFORM set_config('app.restoring', '', true);
  PERFORM pg_temp.eqt('e restore', r, NULL);
  -- platform admin (made in an operator session, as the 20270208 guard needs)
  PERFORM pg_temp.req('', '{}');
  PERFORM set_config('request.jwt.claims', '', true);
  PERFORM set_config('request.jwt.claim.sub', '', true);
  PERFORM set_config('request.jwt.claim.role', '', true);
  INSERT INTO public.users (id, name, tenant_id, roles) VALUES (uGA::text, 'pk ga', tE, ARRAY['GLOBAL_ADMIN']);
  PERFORM pg_temp.as_user(uGA);
  PERFORM pg_temp.req('sales', '{"x-bill-online":"1"}');
  r := pg_temp.try_sql(format('INSERT INTO public.sales ' || sale_cols || ' VALUES (%L, %L, %L, 10, 10, %L, %L, %L::jsonb)',
                              k || 'E4', tE, to_char(now(), 'YYYY-MM-DD'), 'CASH', 'PAID', '[]'));
  PERFORM pg_temp.eqt('e platform admin', r, NULL);
  PERFORM pg_temp.eqt('e no flags from open paths',
    (SELECT count(*)::text FROM public.plan_limit_overages WHERE tenant_id = tE AND doc_id NOT LIKE '%-D_:%'
        AND doc_id NOT LIKE 'restore:%'), '0');
  -- N5b: the restore was allowed and noted ONCE for the locked shop
  PERFORM pg_temp.eqt('e restore noted once',
    (SELECT count(*)::text || '/' || min(reason) FROM public.plan_limit_overages WHERE tenant_id = tE AND doc_id LIKE 'restore:%'), '1/PLAN_ENDED');
  ok := ok || 'e: open and unflagged: collection RPC, write via client_payments, cron, service role, restore, platform admin; customer edit refused'::text;

  -- f. exempt and grace shops bill live
  PERFORM pg_temp.as_user(uX);
  PERFORM pg_temp.req('rpc/process_sale', '{"x-bill-online":"1"}');
  r := pg_temp.try_sell(k || 'F1', tX, uX, 'MOBILE');
  PERFORM pg_temp.eqt('f exempt', r, NULL);
  PERFORM pg_temp.as_user(uG);
  r := pg_temp.try_sell(k || 'F2', tG, uG, 'MOBILE');
  PERFORM pg_temp.eqt('f grace', r, NULL);
  PERFORM pg_temp.eqt('f no flags', (SELECT count(*)::text FROM public.plan_limit_overages WHERE tenant_id IN (tX, tG)), '0');
  ok := ok || 'f: exempt shop and shop in grace bill online, nothing flagged'::text;

  -- g. logins
  PERFORM pg_temp.as_user(uE);
  PERFORM pg_temp.req('users', '{}');
  r := pg_temp.try_sql(format('INSERT INTO public.users (id, name, tenant_id, roles, status) VALUES (%L, %L, %L, ARRAY[''STAFF''], %L)',
                              k || 'G1', 'pk g1', tE, 'ACTIVE'));
  PERFORM pg_temp.refused('g new active login', r);
  r := pg_temp.try_sql(format('INSERT INTO public.users (id, name, tenant_id, roles, status) VALUES (%L, %L, %L, ARRAY[''STAFF''], %L)',
                              k || 'G2', 'pk g2', tE, 'INACTIVE'));
  PERFORM pg_temp.eqt('g inactive login allowed', r, NULL);
  r := pg_temp.try_sql(format('UPDATE public.users SET status = %L WHERE id = %L', 'ACTIVE', k || 'G2'));
  PERFORM pg_temp.refused('g re-activation', r);
  r := pg_temp.try_sql(format('UPDATE public.users SET name = %L WHERE id = %L', 'pk owner renamed', uE::text));
  PERFORM pg_temp.eqt('g owner edits own login', r, NULL);
  ok := ok || 'g: new / re-activated login refused, inactive login and edits allowed'::text;

  -- h. what the apps read
  PERFORM pg_temp.req('rpc/get_plan_usage', '{}');
  j := public.get_plan_usage();
  PERFORM pg_temp.eqt('h locked', j->>'locked', 'true');
  PERFORM pg_temp.eqt('h state', j->>'plan_state', 'ENDED');
  PERFORM pg_temp.eqt('h last plan', j->>'last_plan', 'GROWTH');
  PERFORM pg_temp.eqt('h entries after end', j->>'entries_after_end', '2');
  PERFORM pg_temp.eqt('h ended on = trial end',
    ((j->>'plan_ended_on')::timestamptz = (SELECT trial_end_date FROM public.tenants WHERE id = tE))::text, 'true');
  PERFORM pg_temp.eqt('h bill-limit flags unaffected', j->>'bills_over_limit_accepted', '0');
  PERFORM pg_temp.eqt('h effective plan = plan in use (screens stay visible)', public.get_my_effective_plan(), 'PRO');
  PERFORM pg_temp.eqt('h seat status locked', public.plan_seat_status(tE)->>'locked', 'true');
  ok := ok || ('h: ' || j::text)::text;

  -- i. renewing: what grant_paid_plan writes (plan, plan_paid_until, ACTIVE)
  UPDATE public.tenants SET plan = 'GROWTH', status = 'ACTIVE', plan_paid_until = now() + interval '30 days',
                            plan_after_period = NULL WHERE id = tE;
  PERFORM pg_temp.eqt('i unlocked at once', public.shop_plan_locked(tE)::text, 'false');
  PERFORM pg_temp.req('rpc/process_sale', '{"x-bill-online":"1"}');
  r := pg_temp.try_sell(k || 'I1', tE, uE, 'MOBILE');
  PERFORM pg_temp.eqt('i bill after renew', r, NULL);
  SELECT count(*) INTO n FROM pg_trigger tg JOIN pg_class c ON c.oid = tg.tgrelid
   WHERE tg.tgname = 'trg_zy_plan_lock'
     AND (c.relname = 'tenants' OR c.relname LIKE 'billing%' OR c.relname LIKE 'razorpay%'
          OR c.relname IN ('client_payments', 'supplier_payments', 'accounts', 'transactions'));
  PERFORM pg_temp.eqt('i no lock trigger on tenants / billing / money tables', n::text, '0');
  ok := ok || 'i: renew unlocks on the next read; no lock trigger on tenants, billing or payment tables'::text;

  -- j. grants
  IF has_function_privilege('authenticated', 'public.plan_state_of(uuid)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.shop_plan_locked(uuid)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.plan_lock_switch_on()', 'EXECUTE')
     OR has_function_privilege('anon', 'public.plan_state_of(uuid)', 'EXECUTE')
     OR has_table_privilege('authenticated', 'public._platform_switches', 'SELECT')
     OR has_table_privilege('authenticated', 'public._plan_lock_exempt', 'SELECT')
     OR has_table_privilege('anon', 'public._platform_switches', 'SELECT') THEN
    RAISE EXCEPTION 'FAIL j grants';
  END IF;
  ok := ok || 'j: lock helpers and switch tables closed to anon/authenticated'::text;

  -- k. L1: tables the old guard waved through, written directly by a client
  PERFORM pg_temp.as_user(uP);
  PERFORM set_config('app.restoring', 'on', true);
  INSERT INTO public.products (id, tenant_id, name) VALUES (k || 'KP', tP, 'pk k product');
  INSERT INTO public.inventory_balances (tenant_id, product_id, quantity) VALUES (tP, k || 'KP', 5);
  INSERT INTO public.sales (id, tenant_id, date, "totalAmount", "paidAmount", "paymentMethod", "paymentStatus", items)
    VALUES (k || 'KS', tP, to_char(now(), 'YYYY-MM-DD'), 10, 10, 'CASH', 'PAID', '[]');
  PERFORM set_config('app.restoring', '', true);
  PERFORM pg_temp.req('inventory_balances', '{"x-live-write":"1"}');
  r := pg_temp.try_sql(format('UPDATE public.inventory_balances SET quantity = 105 WHERE product_id = %L', k || 'KP'));
  PERFORM pg_temp.refused('k PATCH inventory_balances live', r);
  PERFORM pg_temp.req('product_batches', '{"x-live-write":"1"}');
  r := pg_temp.try_sql(format('INSERT INTO public.product_batches (tenant_id, product_id, unit_cost, qty_received, qty_remaining) VALUES (%L, %L, 1, 100, 100)', tP, k || 'KP'));
  PERFORM pg_temp.refused('k POST product_batches live', r);
  PERFORM pg_temp.req('sale_items', '{"x-live-write":"1"}');
  r := pg_temp.try_sql(format('INSERT INTO public.sale_items (tenant_id, sale_id, line_no, product_name, quantity, rate) VALUES (%L, %L, 1, %L, 1, 1)', tP, k || 'KS', 'pk extra'));
  PERFORM pg_temp.refused('k POST sale_items onto an old bill live', r);
  PERFORM pg_temp.req('appointments', '{"x-live-write":"1"}');
  r := pg_temp.try_sql(format('INSERT INTO public.appointments (id, tenant_id, start_at) VALUES (gen_random_uuid(), %L, now())', tP));
  PERFORM pg_temp.refused('k POST appointments live', r);
  PERFORM pg_temp.eqt('k stock untouched', (SELECT quantity::text FROM public.inventory_balances WHERE product_id = k || 'KP'), '5');
  -- the same writes without a live header: accepted, each flagged
  PERFORM pg_temp.req('inventory_balances', '{}');
  r := pg_temp.try_sql(format('UPDATE public.inventory_balances SET quantity = 6 WHERE product_id = %L', k || 'KP'));
  PERFORM pg_temp.eqt('k PATCH inventory_balances replay', r, NULL);
  PERFORM pg_temp.req('sale_items', '{}');
  r := pg_temp.try_sql(format('INSERT INTO public.sale_items (tenant_id, sale_id, line_no, product_name, quantity, rate) VALUES (%L, %L, 1, %L, 1, 1)', tP, k || 'KS', 'pk extra'));
  PERFORM pg_temp.eqt('k POST sale_items replay', r, NULL);
  PERFORM pg_temp.eqt('k flagged',
    (SELECT string_agg(split_part(doc_id, ':', 1) || '/' || reason, ',' ORDER BY doc_id) FROM public.plan_limit_overages
      WHERE tenant_id = tP AND doc_kind = 'ENTRY' AND doc_id NOT LIKE 'restore:%'), 'inventory_balances/PLAN_ENDED,sale_items/PLAN_ENDED');
  ok := ok || 'k: inventory_balances, product_batches, sale_items, appointments refused live; replays flagged'::text;

  -- l. resync_purchase_batch is no longer open: no marker, and its writes are flagged
  PERFORM pg_temp.eqt('l not on the open list', public.plan_lock_open_rpc('resync_purchase_batch')::text, 'false');
  PERFORM pg_temp.eqt('l no marker in its body',
    (SELECT (position('app.plan_lock_open' in prosrc) > 0)::text FROM pg_proc WHERE proname = 'resync_purchase_batch'), 'false');
  PERFORM pg_temp.req('rpc/resync_purchase_batch', '{}');
  r := pg_temp.try_sql(format('INSERT INTO public.product_batches (tenant_id, product_id, unit_cost, qty_received, qty_remaining) VALUES (%L, %L, 1, 3, 3)', tP, k || 'KP'));
  PERFORM pg_temp.eqt('l stock written in a replay', r, NULL);
  PERFORM pg_temp.eqt('l flagged', (SELECT count(*)::text FROM public.plan_limit_overages
     WHERE tenant_id = tP AND doc_id LIKE 'product_batches:%' AND source_app = 'INSERT rpc/resync_purchase_batch'), '1');
  ok := ok || 'l: resync_purchase_batch not open; its stock rows are flagged'::text;

  -- m. cron recurring invoices
  PERFORM set_config('app.restoring', 'on', true);
  INSERT INTO public.recurring_invoice_templates (id, tenant_id, client_name, items, is_interstate, frequency, next_run, active)
  VALUES (gen_random_uuid(), tP, 'pk locked', '[{"qty":1,"rate":100,"taxRate":0}]', false, 'MONTHLY', current_date, true),
         (gen_random_uuid(), tA, 'pk active', '[{"qty":1,"rate":100,"taxRate":0}]', false, 'MONTHLY', current_date, true);
  PERFORM set_config('app.restoring', '', true);
  PERFORM pg_temp.req('', '{}');
  PERFORM set_config('request.jwt.claims', '', true);
  PERFORM set_config('request.jwt.claim.sub', '', true);
  PERFORM set_config('request.jwt.claim.role', '', true);
  PERFORM count(*) FROM public.generate_due_recurring_invoices() g WHERE g.tenant_id IN (tP, tA);
  PERFORM pg_temp.eqt('m locked shop: no invoice',
    (SELECT count(*)::text FROM public.invoices WHERE tenant_id = tP AND client_name = 'pk locked'), '0');
  PERFORM pg_temp.eqt('m active shop: invoice made',
    (SELECT count(*)::text FROM public.invoices WHERE tenant_id = tA AND client_name = 'pk active'), '1');
  PERFORM pg_temp.eqt('m locked template not moved on',
    (SELECT (next_run = current_date)::text FROM public.recurring_invoice_templates WHERE tenant_id = tP), 'true');
  PERFORM count(*) FROM public.generate_due_recurring_invoices() g WHERE g.tenant_id IN (tP, tA);
  PERFORM pg_temp.eqt('m one SKIPPED row per template per day',
    (SELECT count(*)::text || '/' || min(reason) FROM public.plan_limit_overages WHERE tenant_id = tP AND doc_kind = 'SKIPPED'), '1/PLAN_ENDED');
  ok := ok || 'm: cron makes no invoice for a locked shop (one SKIPPED row), still does for an active shop'::text;

  -- n. L5 states
  INSERT INTO public.tenants (id, name, slug, plan, status, trial_end_date, plan_paid_until) VALUES
    (gen_random_uuid(), 'pk n1 ' || tag, 'pk-n1-' || tag, 'pro', ' trial ', now() - interval '60 days', NULL),
    (gen_random_uuid(), 'pk n2 ' || tag, 'pk-n2-' || tag, 'PRO', 'TRIAL', NULL, NULL),
    (gen_random_uuid(), 'pk n3 ' || tag, 'pk-n3-' || tag, 'PRO', 'SUSPENDED', NULL, NULL),
    (gen_random_uuid(), 'pk n4 ' || tag, 'pk-n4-' || tag, 'FREE', 'ACTIVE', NULL, NULL),
    (gen_random_uuid(), 'pk n5 ' || tag, 'pk-n5-' || tag, 'growth', 'suspended', NULL, now() - interval '60 days');
  PERFORM pg_temp.eqt('n states',
    (SELECT string_agg(public.plan_state_of(id)->>'state' || '/' || (public.plan_state_of(id)->>'kind'), ',' ORDER BY name)
       FROM public.tenants WHERE name LIKE 'pk n_ ' || tag),
    'ENDED/TRIAL,ACTIVE/TRIAL,ACTIVE/OTHER,ACTIVE/FREE,ENDED/PAID');
  UPDATE public._platform_switches SET enabled = true WHERE key = 'plan_ended_lock_includes_free';
  PERFORM pg_temp.eqt('n never-paid FREE locked only with the second switch',
    (SELECT public.plan_state_of(id)->>'state' || '/' || public.shop_plan_locked(id)::text FROM public.tenants WHERE name = 'pk n4 ' || tag), 'ENDED/true');
  PERFORM pg_temp.eqt('n the second switch does not touch a granted plan',
    (SELECT public.plan_state_of(id)->>'state' FROM public.tenants WHERE name = 'pk n3 ' || tag), 'ACTIVE');
  UPDATE public._platform_switches SET enabled = false WHERE key = 'plan_ended_lock_includes_free';
  ok := ok || 'n: " trial "/pro ENDED, TRIAL without end ACTIVE, unknown status ACTIVE (fail open), FREE locked only by plan_ended_lock_includes_free'::text;

  -- o. L6: paperwork on an existing invoice / estimate
  PERFORM pg_temp.as_user(uP);
  PERFORM set_config('app.restoring', 'on', true);
  INSERT INTO public.invoices (id, tenant_id, invoice_number, invoice_date, amount, grand_total, status)
    VALUES (k || 'OI', tP, 'PKO-' || tag, to_char(now(), 'YYYY-MM-DD'), 100, 100, 'PENDING');
  INSERT INTO public.estimates (id, tenant_id, estimate_number, status) VALUES (k || 'OE', tP, 'PKE-' || tag, 'DRAFT');
  PERFORM set_config('app.restoring', '', true);
  PERFORM pg_temp.req('invoices', '{"x-live-write":"1"}');
  r := pg_temp.try_sql(format('UPDATE public.invoices SET vehicle_no = %L, eway_no = %L, transport = %L::jsonb, delivery_status = %L WHERE id = %L',
                              'KA01AB1234', '123456789012', '{"mode":"road"}', 'IN_TRANSIT', k || 'OI'));
  PERFORM pg_temp.eqt('o e-way bill + delivery on an existing invoice', r, NULL);
  r := pg_temp.try_sql(format('UPDATE public.invoices SET paid_amount = 100, payment_status = %L, status = %L WHERE id = %L', 'PAID', 'PAID', k || 'OI'));
  PERFORM pg_temp.eqt('o collecting on it', r, NULL);
  r := pg_temp.try_sql(format('UPDATE public.invoices SET status = %L WHERE id = %L', 'CANCELLED', k || 'OI'));
  PERFORM pg_temp.refused('o cancelling it is a change', r);
  r := pg_temp.try_sql(format('UPDATE public.invoices SET amount = 120 WHERE id = %L', k || 'OI'));
  PERFORM pg_temp.refused('o changing its amount', r);
  PERFORM pg_temp.req('estimates', '{"x-live-write":"1"}');
  r := pg_temp.try_sql(format('UPDATE public.estimates SET status = %L WHERE id = %L', 'SENT', k || 'OE'));
  PERFORM pg_temp.eqt('o estimate Mark sent', r, NULL);
  PERFORM pg_temp.eqt('o paperwork not flagged', (SELECT count(*)::text FROM public.plan_limit_overages
     WHERE tenant_id = tP AND (doc_id LIKE 'invoices:%' OR doc_id LIKE 'estimates:%')), '0');
  ok := ok || 'o: e-way / delivery / collection on an invoice and estimate Mark sent allowed and unflagged; cancel and amount change refused'::text;

  -- p. L2: only "1" or "true" is live
  PERFORM pg_temp.req('products', '{"x-live-write":"yes"}');
  r := pg_temp.try_sql(format('UPDATE public.products SET name = %L WHERE id = %L', 'pk p1', k || 'KP'));
  PERFORM pg_temp.eqt('p "yes" is not live', r, NULL);
  PERFORM pg_temp.req('products', '{"x-live-write":"2"}');
  r := pg_temp.try_sql(format('UPDATE public.products SET name = %L WHERE id = %L', 'pk p2', k || 'KP'));
  PERFORM pg_temp.eqt('p "2" is not live', r, NULL);
  PERFORM pg_temp.req('products', '{"x-live-write":" TRUE "}');
  r := pg_temp.try_sql(format('UPDATE public.products SET name = %L WHERE id = %L', 'pk p3', k || 'KP'));
  PERFORM pg_temp.refused('p "true" is live', r);
  PERFORM pg_temp.req('rpc/process_sale', '{"x-bill-online":"true"}');
  r := pg_temp.try_sell(k || 'P4', tP, uP, 'MOBILE');
  PERFORM pg_temp.refused('p x-bill-online true', r);
  ok := ok || 'p: header "yes" / "2" not live (flagged), "1" / "true" live (refused)'::text;

  -- q. one flag per entry per day; usage counts entries
  PERFORM pg_temp.req('products', '{}');
  r := pg_temp.try_sql(format('UPDATE public.products SET name = %L WHERE id = %L', 'pk q1', k || 'KP'));
  PERFORM pg_temp.req('products', '{}');
  r := pg_temp.try_sql(format('UPDATE public.products SET name = %L WHERE id = %L', 'pk q2', k || 'KP'));
  PERFORM pg_temp.eqt('q product edited 4 times today: one flag',
    (SELECT count(*)::text FROM public.plan_limit_overages WHERE tenant_id = tP AND doc_id LIKE 'products:' || k || 'KP:%'), '1');
  PERFORM pg_temp.eqt('q flag key is entry + India day',
    (SELECT split_part(doc_id, ':', 3) FROM public.plan_limit_overages WHERE tenant_id = tP AND doc_id LIKE 'products:' || k || 'KP:%'),
    to_char(now() AT TIME ZONE 'Asia/Kolkata', 'YYYY-MM-DD'));
  PERFORM pg_temp.req('rpc/get_plan_usage', '{}');
  j := public.get_plan_usage();
  PERFORM pg_temp.eqt('q entries after end = distinct entries, not cron skips',
    j->>'entries_after_end', (SELECT count(DISTINCT regexp_replace(doc_id, ':[^:]*$', ''))::text
                                FROM public.plan_limit_overages WHERE tenant_id = tP AND doc_kind = 'ENTRY' AND reason = 'PLAN_ENDED'
                                 AND doc_id NOT LIKE 'restore:%'));
  ok := ok || ('q: one flag per entry per day; entries_after_end ' || (j->>'entries_after_end'))::text;

  -- r. the open marker: every open RPC carries it; honoured only for the RPC being served
  PERFORM pg_temp.eqt('r every open RPC on this database marks itself',
    (SELECT count(*)::text FROM pg_proc p WHERE p.pronamespace = 'public'::regnamespace AND public.plan_lock_open_rpc(p.proname)
        AND position(format('set_config(''app.plan_lock_open'', %L, true)', p.proname) in p.prosrc) = 0), '0');
  PERFORM set_config('app.restoring', 'on', true);
  INSERT INTO public.clients (id, tenant_id, name) VALUES (k || 'RC', tP, 'pk r client');
  PERFORM set_config('app.restoring', '', true);
  PERFORM pg_temp.req('rpc/recompute_client_outstanding', '{"x-live-write":"1"}');
  r := pg_temp.try_sql(format('SELECT public.recompute_client_outstanding(%L::uuid, %L)', tP, k || 'RC'));
  PERFORM pg_temp.eqt('r the real open RPC, served as itself', r, NULL);
  -- the same function reached from inside another request (as a helper of a
  -- locked RPC): its marker names it, the request does not -> not open
  PERFORM pg_temp.req('rpc/process_sale', '{"x-live-write":"1"}');
  r := pg_temp.try_sql(format('SELECT public.recompute_client_outstanding(%L::uuid, %L)', tP, k || 'RC'));
  -- recompute_client_outstanding always writes the client row (through
  -- _recalc_outstanding_for_client: UPDATE public.clients ... WHERE id = ...),
  -- so served under another RPC with a live header it can only be refused.
  PERFORM pg_temp.eqt('r the helper writes a guarded row',
    (SELECT (position('UPDATE public.clients' in prosrc) > 0)::text FROM pg_proc WHERE proname = '_recalc_outstanding_for_client'), 'true');
  PERFORM pg_temp.refused('r helper inside another RPC is not open', r);
  PERFORM pg_temp.req('rpc/process_sale', '{"x-live-write":"1"}');
  PERFORM set_config('app.plan_lock_open', 'process_sale', true);
  r := pg_temp.try_sql(format('UPDATE public.clients SET name = %L WHERE id = %L', 'pk r2', k || 'RC'));
  PERFORM pg_temp.refused('r a marker naming a locked RPC opens nothing', r);
  ok := ok || 'r: all open RPCs carry the marker; the real one runs live; a marker only opens the RPC being served'::text;

  -- s. N1: deletes go through the lock even where trg_soft_delete runs first
  PERFORM pg_temp.as_user(uP);
  PERFORM set_config('app.restoring', 'on', true);
  INSERT INTO public.products (id, tenant_id, name) VALUES (k || 'SP1', tP, 'pk s1'), (k || 'SP2', tP, 'pk s2');
  INSERT INTO public.clients (id, tenant_id, name) VALUES (k || 'SC1', tP, 'pk s c1');
  INSERT INTO public.invoices (id, tenant_id, invoice_number, invoice_date, amount, grand_total, status)
    VALUES (k || 'SI1', tP, 'PKS-' || tag, to_char(now(), 'YYYY-MM-DD'), 50, 50, 'PENDING');
  INSERT INTO public.sales (id, tenant_id, date, "totalAmount", "paidAmount", "paymentMethod", "paymentStatus", items)
    VALUES (k || 'SS1', tP, to_char(now(), 'YYYY-MM-DD'), 10, 10, 'CASH', 'PAID', '[]');
  PERFORM set_config('app.restoring', '', true);
  PERFORM pg_temp.req('products', '{"x-live-write":"1"}');
  PERFORM pg_temp.refused('s product delete live', pg_temp.try_sql(format('DELETE FROM public.products WHERE id = %L', k || 'SP1')));
  PERFORM pg_temp.req('clients', '{"x-live-write":"1"}');
  PERFORM pg_temp.refused('s client delete live', pg_temp.try_sql(format('DELETE FROM public.clients WHERE id = %L', k || 'SC1')));
  PERFORM pg_temp.req('invoices', '{"x-live-write":"1"}');
  PERFORM pg_temp.refused('s invoice delete live', pg_temp.try_sql(format('DELETE FROM public.invoices WHERE id = %L', k || 'SI1')));
  PERFORM pg_temp.req('sales', '{"x-bill-online":"1"}');
  PERFORM pg_temp.refused('s sale delete live', pg_temp.try_sql(format('DELETE FROM public.sales WHERE id = %L', k || 'SS1')));
  PERFORM pg_temp.eqt('s nothing soft-deleted',
    (SELECT count(*)::text FROM (
       SELECT deleted_at FROM public.products WHERE id = k || 'SP1' UNION ALL
       SELECT deleted_at FROM public.clients WHERE id = k || 'SC1' UNION ALL
       SELECT deleted_at FROM public.invoices WHERE id = k || 'SI1' UNION ALL
       SELECT deleted_at FROM public.sales WHERE id = k || 'SS1') d WHERE deleted_at IS NOT NULL), '0');
  PERFORM pg_temp.req('products', '{}');
  r := pg_temp.try_sql(format('DELETE FROM public.products WHERE id = %L', k || 'SP2'));
  PERFORM pg_temp.eqt('s queued delete accepted', r, NULL);
  PERFORM pg_temp.eqt('s queued delete soft-deleted and flagged',
    (SELECT (deleted_at IS NOT NULL)::text FROM public.products WHERE id = k || 'SP2') || '/' ||
    (SELECT count(*)::text || ':' || min(source_app) FROM public.plan_limit_overages WHERE tenant_id = tP AND doc_id LIKE 'products:' || k || 'SP2:%'),
    'true/1:DELETE products');
  -- the general rule: no BEFORE row trigger that sorts ahead of the guard on a
  -- guarded table may cancel a write and write something else instead, unless
  -- an earlier lock guard covers that event ("0_plan_lock_delete" for DELETE).
  -- A new trigger with an early name that breaks this fails here.
  PERFORM pg_temp.eqt('s no early rewriting trigger ahead of the guard',
    (SELECT COALESCE(string_agg(c.relname || '.' || t.tgname, ','), '')
       FROM pg_trigger t JOIN pg_class c ON c.oid = t.tgrelid JOIN pg_proc f ON f.oid = t.tgfoid
      WHERE NOT t.tgisinternal AND c.relnamespace = 'public'::regnamespace
        AND (t.tgtype & 1) = 1 AND (t.tgtype & 2) <> 0
        AND EXISTS (SELECT 1 FROM pg_trigger g WHERE g.tgrelid = t.tgrelid AND g.tgname = 'trg_zy_plan_lock')
        AND t.tgname NOT IN ('trg_zy_plan_lock', '0_plan_lock_delete')
        AND t.tgname COLLATE "C" < 'trg_zy_plan_lock'
        AND f.prosrc ~* 'return\s+null'
        AND f.prosrc ~* '(\minsert\s+into\M|\mupdate\M\s|\mdelete\s+from\M|\mexecute\M)'
        AND NOT ((t.tgtype & 28) = 8   -- DELETE only, and the delete guard runs first
                 AND EXISTS (SELECT 1 FROM pg_trigger d WHERE d.tgrelid = t.tgrelid AND d.tgname = '0_plan_lock_delete'
                               AND d.tgname COLLATE "C" < t.tgname COLLATE "C"))), '');
  PERFORM pg_temp.eqt('s every soft-delete table carries the delete guard',
    (SELECT count(*)::text FROM pg_trigger t
      WHERE t.tgname = 'trg_soft_delete'
        AND EXISTS (SELECT 1 FROM pg_trigger g WHERE g.tgrelid = t.tgrelid AND g.tgname = 'trg_zy_plan_lock')
        AND NOT EXISTS (SELECT 1 FROM pg_trigger d WHERE d.tgrelid = t.tgrelid AND d.tgname = '0_plan_lock_delete')), '0');
  ok := ok || 'n1/s: deletes of sale, product, client, invoice refused live (nothing soft-deleted); queued delete flagged; no early rewriting trigger'::text;

  -- w. N5a: a DRAFT invoice issued while locked is new business
  PERFORM set_config('app.restoring', 'on', true);
  INSERT INTO public.invoices (id, tenant_id, invoice_number, invoice_date, amount, grand_total, status)
    VALUES (k || 'WD', tP, 'PKW-' || tag, to_char(now(), 'YYYY-MM-DD'), 70, 70, 'DRAFT');
  PERFORM set_config('app.restoring', '', true);
  PERFORM pg_temp.req('invoices', '{"x-live-write":"1"}');
  PERFORM pg_temp.refused('w draft issued live', pg_temp.try_sql(format('UPDATE public.invoices SET status = %L WHERE id = %L', 'PENDING', k || 'WD')));
  PERFORM pg_temp.req('invoices', '{}');
  r := pg_temp.try_sql(format('UPDATE public.invoices SET status = %L WHERE id = %L', 'PENDING', k || 'WD'));
  PERFORM pg_temp.eqt('w draft issued queued: accepted', r, NULL);
  PERFORM pg_temp.eqt('w and flagged', (SELECT count(*)::text FROM public.plan_limit_overages WHERE tenant_id = tP AND doc_id LIKE 'invoices:' || k || 'WD:%'), '1');
  ok := ok || 'w: DRAFT -> PENDING refused live, flagged queued'::text;

  -- u. N3: edit_supplier_payment (open) calls other open RPCs; stays open
  PERFORM pg_temp.eqt('u edit_supplier_payment calls another open RPC',
    (SELECT (prosrc ~ 'settle_supplier_payment|delete_supplier_payment')::text FROM pg_proc WHERE proname = 'edit_supplier_payment'), 'true');
  PERFORM pg_temp.eqt('u every marker is the set-when-empty form',
    (SELECT count(*)::text FROM pg_proc p WHERE p.pronamespace = 'public'::regnamespace AND public.plan_lock_open_rpc(p.proname)
        AND position(format('IF COALESCE(current_setting(''app.plan_lock_open'', true), '''') = '''' THEN PERFORM set_config(''app.plan_lock_open'', %L, true); END IF;', p.proname) in p.prosrc) = 0), '0');
  PERFORM set_config('app.restoring', 'on', true);
  INSERT INTO public.suppliers (id, tenant_id, name) VALUES (k || 'US', tP, 'pk u supplier');
  INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance, is_default) VALUES (k || 'UA', tP, 'Cash', 'CASH', 0, true);
  INSERT INTO public.supplier_payments (id, tenant_id, supplier_id, supplier_name, amount, payment_method, date, account_id)
    VALUES (k || 'UPAY', tP, k || 'US', 'pk u supplier', 40, 'CASH', current_date, k || 'UA');
  PERFORM set_config('app.restoring', '', true);
  PERFORM pg_temp.req('rpc/edit_supplier_payment', '{"x-live-write":"1"}');
  r := pg_temp.try_sql(format('SELECT public.edit_supplier_payment(%L::uuid, %L, 55, %L, current_date, NULL, NULL, %L)', tP, k || 'UPAY', 'CASH', k || 'UA'));
  PERFORM pg_temp.eqt('u edit_supplier_payment live: accepted', r, NULL);
  PERFORM pg_temp.eqt('u and nothing flagged',
    (SELECT count(*)::text FROM public.plan_limit_overages WHERE tenant_id = tP AND source_app LIKE '%rpc/edit_supplier_payment'), '0');
  ok := ok || 'u: edit_supplier_payment (calls delete/settle) live: accepted, 0 flags'::text;

  -- v. N4: an id holding ':' counts as one entry per product
  PERFORM pg_temp.req('products', '{}');
  FOR n IN 1..5 LOOP
    r := pg_temp.try_sql(format('INSERT INTO public.products (id, tenant_id, name) VALUES (%L, %L, %L)', 'pkv:' || tag || ':' || n, tP, 'pk v'));
    PERFORM pg_temp.eqt('v colon product taken', r, NULL);
  END LOOP;
  PERFORM pg_temp.req('rpc/get_plan_usage', '{}');
  j := public.get_plan_usage();
  PERFORM pg_temp.eqt('v five colon ids = five entries',
    (SELECT count(DISTINCT regexp_replace(doc_id, ':[^:]*$', ''))::text FROM public.plan_limit_overages
      WHERE tenant_id = tP AND doc_id LIKE 'products:pkv:' || tag || ':%'), '5');
  PERFORM pg_temp.eqt('v usage counts them',
    j->>'entries_after_end', (SELECT count(DISTINCT regexp_replace(doc_id, ':[^:]*$', ''))::text
      FROM public.plan_limit_overages WHERE tenant_id = tP AND doc_kind = 'ENTRY' AND reason = 'PLAN_ENDED' AND doc_id NOT LIKE 'restore:%'));
  ok := ok || ('v: 5 colon ids -> 5 entries; entries_after_end ' || (j->>'entries_after_end'))::text;

  -- x. N5c: TRIAL with a paid period still running is paid-active
  INSERT INTO public.tenants (id, name, slug, plan, status, trial_end_date, plan_paid_until) VALUES
    (gen_random_uuid(), 'pk x1 ' || tag, 'pk-x1-' || tag, 'PRO', 'TRIAL', now() - interval '60 days', now() + interval '200 days'),
    (gen_random_uuid(), 'pk x2 ' || tag, 'pk-x2-' || tag, 'PRO', 'TRIAL', now() - interval '60 days', now() - interval '60 days');
  PERFORM pg_temp.eqt('x TRIAL + future paid = ACTIVE/PAID, not locked; TRIAL + past paid = trial rule',
    (SELECT string_agg(public.plan_state_of(id)->>'state' || '/' || (public.plan_state_of(id)->>'kind') || '/' || public.shop_plan_locked(id)::text, ',' ORDER BY name)
       FROM public.tenants WHERE name LIKE 'pk x_ ' || tag),
    'ACTIVE/PAID/false,ENDED/TRIAL/true');
  ok := ok || 'x: TRIAL with a future paid period is ACTIVE/PAID (never locked); restore noted once (e)'::text;

  -- t. N2: recurring after a lock: one invoice, then the next boundary
  DECLARE
    tR uuid := gen_random_uuid();
  BEGIN
    INSERT INTO public.tenants (id, name, slug, plan, status, plan_paid_until)
      VALUES (tR, 'pk renew ' || tag, 'pk-t-' || tag, 'PRO', 'ACTIVE', now() - interval '60 days');
    PERFORM set_config('app.restoring', 'on', true);
    INSERT INTO public.recurring_invoice_templates (id, tenant_id, client_name, items, is_interstate, frequency, next_run, active)
    VALUES (gen_random_uuid(), tR, 'pk t locked', '[{"qty":1,"rate":100,"taxRate":0}]', false, 'MONTHLY', current_date - 70, true),
           (gen_random_uuid(), tA, 'pk t never', '[{"qty":1,"rate":100,"taxRate":0}]', false, 'MONTHLY', current_date - 70, true);
    PERFORM set_config('app.restoring', '', true);
    PERFORM pg_temp.req('', '{}');
    PERFORM set_config('request.jwt.claims', '', true);
    PERFORM set_config('request.jwt.claim.sub', '', true);
    PERFORM set_config('request.jwt.claim.role', '', true);
    PERFORM count(*) FROM public.generate_due_recurring_invoices() g WHERE g.tenant_id = tR;   -- locked: skipped
    PERFORM pg_temp.eqt('t skipped while locked',
      (SELECT count(*)::text FROM public.invoices WHERE tenant_id = tR AND client_name = 'pk t locked'), '0');
    UPDATE public.tenants SET plan_paid_until = now() + interval '1 year' WHERE id = tR;   -- renewed
    PERFORM public.plan_lock_cache_clear();
    FOR n IN 1..3 LOOP   -- three daily runs (same day here: next_run decides)
      PERFORM count(*) FROM public.generate_due_recurring_invoices() g WHERE g.tenant_id IN (tR, tA);
    END LOOP;
    PERFORM pg_temp.eqt('t renewed: exactly one invoice, next_run after today',
      (SELECT count(*)::text FROM public.invoices WHERE tenant_id = tR AND client_name = 'pk t locked') || '/' ||
      (SELECT (next_run > current_date)::text FROM public.recurring_invoice_templates WHERE tenant_id = tR), '1/true');
    PERFORM pg_temp.eqt('t never locked: catch-up as before (one per missed month)',
      (SELECT count(*)::text FROM public.invoices WHERE tenant_id = tA AND client_name = 'pk t never'), '3');
  END;
  ok := ok || 't: 70 days overdue, renewed, 3 runs -> 1 invoice, next_run past today; never-locked template catches up as before'::text;

  RAISE EXCEPTION 'ALL OK (rolled back): %', array_to_string(ok, ' | ');
END
$t$;
