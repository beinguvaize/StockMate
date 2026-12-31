-- ==============================================================
-- SECURITY DEFINER functions have a fixed search_path (20270205)
-- ==============================================================
-- One DO block ending in RAISE EXCEPTION ('ALL OK ...' or 'FAIL ...'), so
-- nothing persists (the staff account made in d2 is rolled back too).
-- Run on DEV:  supabase db query --linked -f supabase/tests/definer_functions_fixed_search_path_test.sql
-- With 20270205 undone, d1 fails (no search_path) and d2 fails (with the
-- caller's search_path set to pg_catalog, crypt() is not found).
--
--   d1  each of the 30: search_path as set, SECURITY DEFINER, VOLATILE;
--       body md5 as production's where the body has not changed since
--       (rows with NULL: later migrations change it on purpose, so no md5
--       pin; edit_sale instead must keep process_sale's cost loop)
--   d2  create_staff_account works whatever the caller's search_path is:
--       called with search_path = pg_catalog it makes the auth user with a
--       bcrypt password and the public.users row in the given shop
--   d3  no SECURITY DEFINER function in public is left without a
--       search_path, apart from DEV-only functions production does not have
--   d4  PUBLIC, anon and authenticated hold CREATE on no non-system schema
--   d5  they hold only SELECT, INSERT, UPDATE, DELETE on tables in public, and
--       by default on new ones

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


DO $t$
DECLARE
  r  record;
  k  text := substr(md5(random()::text), 1, 8);
  t  uuid := gen_random_uuid();
  u  uuid;
  ok text[] := '{}';
  left_over text;
BEGIN
  -- d1
  FOR r IN SELECT * FROM (VALUES
    ('public._fifo_replay_client_payments(uuid,text)', NULL, 'public'),  -- 20270233 adds the client lock
    ('public._recalc_outstanding_for_client(uuid,text)', '1bc22ac417ff0bdff6192051dc442c14', 'public'),
    ('public._trg_payments_recalc_outstanding()', '3985fab518841e824fcf2df00b56d4d2', 'public'),
    ('public.adjust_inventory_atomic(text,uuid,numeric,text,text,uuid,text,text,text,boolean,numeric,text)', '603a93e007941efeb32a435981d6771d', 'public'),
    ('public.apply_client_balance_delta(text,numeric,uuid)', 'ff1845d97863da1ddfc69024af762dfe', 'public'),
    ('public.apply_product_stock_delta(text,numeric,uuid)', '3dc03274555b9f73e77ed85c4859d330', 'public'),
    ('public.audit_outstanding_drift(numeric)', '4b3a8c2b61b1abd9763973020585f59e', 'public'),
    ('public.auto_create_vehicle_inventory_location()', '0e4d912e7a0644d6980b602fd18b70ff', 'public'),
    ('public.complete_production_order(uuid,uuid)', '6f57bd910b4cdae15e6869403aaddf43', 'public'),
    ('public.create_staff_account(text,text,text[],text,uuid)', '4549b3c50d605f9104fd668b4cca422e', 'public, extensions'),
    ('public.dispatch_sale(text,uuid)', 'f40a2fd1bbfa2837ff929ffa58dbc0c2', 'public'),  -- 20270237 adds the client lock
    ('public.dispatch_vehicle_route(text,text,text,numeric,jsonb,jsonb,uuid,text,numeric,text)', '2b1c781b7bad67627a08bb5187774a92', 'public'),
    ('public.edit_sale(text,jsonb,numeric,text,text,numeric,text,text,uuid,uuid,boolean,numeric)', NULL, 'public'),
    ('public.generate_due_recurring_invoices()', NULL, 'public'),
    ('public.get_dashboard_kpis(uuid,text)', '721ae9269d07563e56e76064f66ff6b4', 'public'),
    ('public.get_gl_balances(uuid)', '6da2e17942e9b4dbe7eb896d849eed11', 'public'),
    ('public.get_pl_ranged(uuid,date,date)', '26524b8fd84f2de501e2a0e2f6dbfb28', 'public'),
    ('public.lock_van_opening_stock(text,text,uuid)', '31541b89cf46bfb6c0eed0f384c2db60', 'public'),
    ('public.process_sales_return(text,uuid,text,text,text,text,jsonb,numeric,text,date,numeric,text)', 'deea62832506c3b15210522a66f0953a', 'public'),  -- 20270237 adds the client lock, 20270240 the deleted-bill refusal
    ('public.recompute_client_outstanding(uuid,text)', NULL, 'public'),
    ('public.reconcile_vehicle_route(text,numeric,jsonb,numeric,uuid)', NULL, 'public'),
    ('public.record_platform_error(uuid,uuid,text,text,text,text,text,text,text,text)', '808170fb97101d96121ba43f89a8b079', 'public'),
    ('public.record_van_damage(text,text,numeric,text,text,text,uuid,text)', 'a005be41024a12ee058057084605738a', 'public'),
    ('public.reverse_sales_return(text,uuid)', '96b93b7de5171b51e86e564a593668f7', 'public'),  -- 20270237 adds the client lock
    ('public.seed_tenant_chart_of_accounts()', NULL, 'public'),
    ('public.set_invoice_delivery(text,boolean,uuid)', '56512e74371f9d7d283b180b8d416b5e', 'public'),
    ('public.soft_delete_row()', '7c79b90833e84ad81ee87a88ebdc184e', 'public'),
    ('public.submit_van_eod(text,text,uuid,jsonb)', 'c75cdff0f420f5b024ee90bb7241a6ec', 'public'),
    ('public.sync_product_stock_sum()', '1a73bf03177fb50a1bce4f0ba2320716', 'public'),
    -- 20270228 and 20270230 change unvoid_sale, 20270237 adds the client lock
    ('public.unvoid_sale(text,numeric,uuid)', '09fcfa319c999008627cfe6acdefaca3', 'public')) AS x(sig, md5, target) LOOP
    IF to_regprocedure(r.sig) IS NULL THEN RAISE EXCEPTION 'FAIL d1: % missing', r.sig; END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_proc p, unnest(p.proconfig) c
                    WHERE p.oid = to_regprocedure(r.sig) AND c = 'search_path=' || r.target) THEN
      RAISE EXCEPTION 'FAIL d1: % has settings %, want search_path=%',
        r.sig, (SELECT proconfig::text FROM pg_proc WHERE oid = to_regprocedure(r.sig)), r.target;
    END IF;
    IF (SELECT prosecdef::text || '|' || provolatile::text FROM pg_proc WHERE oid = to_regprocedure(r.sig)) <> 'true|v' THEN
      RAISE EXCEPTION 'FAIL d1: % SECURITY DEFINER or volatility changed', r.sig;
    END IF;
    IF r.md5 IS NOT NULL THEN
      IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure(r.sig)) <> r.md5 THEN
        RAISE EXCEPTION 'FAIL d1: % body changed', r.sig;
      END IF;
    ELSIF r.sig LIKE 'public.edit_sale(%' THEN
      -- Bodies that later migrations change on purpose (edit_sale: bill-date
      -- check, security fixes; the four other NULL rows likewise) are not
      -- pinned to one version's md5. 20270205 only set search_path, which is
      -- checked above. edit_sale also keeps a structural check: its cost loop
      -- is still exactly process_sale's.
      IF pg_temp.cost_loop((SELECT prosrc FROM pg_proc WHERE oid = to_regprocedure(r.sig))) IS NULL
         OR pg_temp.cost_loop((SELECT prosrc FROM pg_proc WHERE oid = to_regprocedure(r.sig)))
            IS DISTINCT FROM pg_temp.cost_loop((SELECT prosrc FROM pg_proc WHERE proname = 'process_sale' AND pronamespace = 'public'::regnamespace)) THEN
        RAISE EXCEPTION 'FAIL d1: % cost loop no longer process_sale''s', r.sig;
      END IF;
    END IF;
  END LOOP;
  ok := ok || 'd1 30 functions: fixed search_path; pinned bodies unchanged, edit_sale cost loop in step'::text;

  -- d2
  INSERT INTO public.tenants (id, name, slug) VALUES (t, 'staff acct test ' || k, 'staff-acct-test-' || k);
  PERFORM set_config('search_path', 'pg_catalog', true);
  u := public.create_staff_account('staff-' || k || '@example.test', 'pw-' || k, ARRAY['STAFF'], 'staff ' || k, t);
  PERFORM set_config('search_path', '"$user", public, extensions', true);
  IF NOT EXISTS (SELECT 1 FROM auth.users WHERE id = u AND encrypted_password LIKE '$2%'
                   AND encrypted_password = extensions.crypt('pw-' || k, encrypted_password)) THEN
    RAISE EXCEPTION 'FAIL d2: auth user missing or password not bcrypt';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.users WHERE id = u::text AND tenant_id = t AND roles = ARRAY['STAFF']) THEN
    RAISE EXCEPTION 'FAIL d2: public.users row missing';
  END IF;
  ok := ok || 'd2 create_staff_account works under a hostile search_path'::text;

  -- d3
  SELECT string_agg(p.oid::regprocedure::text, ', ') INTO left_over
    FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
   WHERE n.nspname = 'public' AND p.prosecdef
     AND NOT EXISTS (SELECT 1 FROM unnest(coalesce(p.proconfig, '{}')) c WHERE c LIKE 'search_path=%')
     -- DEV-only (production does not have these; not part of 20270205):
     AND p.oid NOT IN (
       coalesce(to_regprocedure('public.sync_client_outstanding_balance(uuid)')::oid, 0),
       coalesce(to_regprocedure('public.create_order(uuid,text,text,text,text,jsonb,numeric,numeric,numeric,text,date,text)')::oid, 0),
       coalesce(to_regprocedure('public.resolve_price(text,text,integer,uuid)')::oid, 0));
  IF left_over IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL d3: SECURITY DEFINER without search_path: %', left_over;
  END IF;
  ok := ok || 'd3 no other DEFINER function without search_path'::text;

  -- d4 (20270243): functions with search_path = public are only as safe as the
  -- right to create in public
  SELECT string_agg(format('%s: %s', n.nspname, CASE WHEN a.grantee = 0 THEN 'PUBLIC' ELSE a.grantee::regrole::text END), ', ') INTO left_over
    FROM pg_namespace n, aclexplode(COALESCE(n.nspacl, acldefault('n', n.nspowner))) a
   WHERE n.nspname !~ '^pg_' AND n.nspname <> 'information_schema' AND a.privilege_type = 'CREATE'
     AND a.grantee IN (0, 'anon'::regrole, 'authenticated'::regrole);
  IF left_over IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL d4: CREATE on a schema held by %', left_over;
  END IF;
  ok := ok || 'd4 no schema gives CREATE to PUBLIC, anon or authenticated'::text;

  -- d5 (20270244): row security does not cover TRUNCATE. Default privileges of
  -- supabase_admin are the vendor's (postgres cannot change them).
  SELECT string_agg(DISTINCT x, ', ') INTO left_over FROM (
    SELECT c.relname::text FROM pg_class c, aclexplode(c.relacl) a
     WHERE c.relnamespace = 'public'::regnamespace AND c.relkind IN ('r', 'p', 'v', 'm', 'f')
       AND a.grantee IN (0, 'anon'::regrole, 'authenticated'::regrole) AND a.privilege_type IN ('TRUNCATE', 'REFERENCES', 'TRIGGER', 'MAINTAIN')
    UNION ALL
    SELECT 'default privileges of ' || d.defaclrole::regrole FROM pg_default_acl d, aclexplode(d.defaclacl) a
     WHERE d.defaclrole <> to_regrole('supabase_admin') AND d.defaclnamespace IN (0, 'public'::regnamespace) AND d.defaclobjtype = 'r'
       AND a.grantee IN (0, 'anon'::regrole, 'authenticated'::regrole) AND a.privilege_type IN ('TRUNCATE', 'REFERENCES', 'TRIGGER', 'MAINTAIN')) y(x);
  IF left_over IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL d5: PUBLIC, anon or authenticated may truncate, reference, add triggers to or maintain: %', left(left_over, 400);
  END IF;
  ok := ok || 'd5 no TRUNCATE, REFERENCES, TRIGGER, MAINTAIN for PUBLIC, anon or authenticated in public'::text;

  RAISE EXCEPTION 'ALL OK (rolled back, % checks): %', cardinality(ok), array_to_string(ok, ' || ');
END
$t$;
