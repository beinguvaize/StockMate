-- ==============================================================
-- Off and removed logins lose access (20270212)
-- ==============================================================
-- One DO block ending in RAISE EXCEPTION ('ALL OK ...' or 'FAIL ...'), so
-- nothing persists. Throwaway shop with fresh ids every run. Calls are made
-- as role authenticated with JWT claims set, as PostgREST does.
-- Run on DEV: supabase db query --linked -f <this file>. Without 20270212,
-- o1 fails.
--
-- Shop A: owner OA, staff SI (switched off), staff SD (removed), staff SW
-- (status ' inactive ', odd spacing and case), global admin GA.
--   o1  an off login: no shop, every helper false, reads 0 rows
--   o2  an off login cannot insert or update through RLS
--   o3  an off login: process_sale, edit_sale, process_purchase,
--       settle_client_payment, settle_sale_payment refused, nothing written
--   o4  a removed login: same as o1 and o3 (process_sale)
--   o5  ' inactive ' with odd spacing/case is off too
--   o6  kept: the owner and an active staff read and sell as before; an
--       unknown status (e.g. 'ON_LEAVE') or NULL stays on
--   o7  re-activation restores access on the next statement
--   o8  an active global admin keeps platform access; a switched-off one loses it
--   o9  no signed-in user (service role, cron, SQL): unchanged
--   o10 the 19 functions (16 without the till PIN three): SECURITY DEFINER, volatility as before, the rule
--       present once
--   o11 an off owner: backup/restore owner check and till PIN (where it exists) refused; the
--       same owner re-activated passes both

CREATE OR REPLACE FUNCTION pg_temp.as_user(p_u text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('sub', p_u, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', p_u, true);
END $$;
CREATE OR REPLACE FUNCTION pg_temp.no_user() RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claims', '', true);
  PERFORM set_config('request.jwt.claim.sub', '', true);
END $$;

-- What a login sees and may do (as authenticated): helper answers + row counts.
CREATE OR REPLACE FUNCTION pg_temp.sees(p_u text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE j jsonb;
BEGIN
  PERFORM pg_temp.as_user(p_u);
  EXECUTE 'SET LOCAL ROLE authenticated';
  j := jsonb_build_object(
    'tenant', public.current_tenant_id(),
    'member', public.is_tenant_member(), 'admin', public.is_tenant_admin(), 'gadmin', public.is_global_admin(),
    'daybook', public.can_write_daybook(), 'inv', public.can_write_inventory('edit'),
    'users', public.can_manage_users(), 'settings', public.can_edit_settings(), 'payroll', public.can_edit_payroll(),
    'may_sales', public.caller_may('sales', 'edit'),
    'sales', (SELECT count(*) FROM public.sales), 'products', (SELECT count(*) FROM public.products),
    'clients', (SELECT count(*) FROM public.clients), 'tenants', (SELECT count(*) FROM public.tenants));
  EXECUTE 'RESET ROLE';
  RETURN j;
END $$;

-- process_sale as p_u; returns the error text or NULL.
CREATE OR REPLACE FUNCTION pg_temp.sell(p_u text, p_t uuid, p_id text, p_prod text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE err text;
BEGIN
  PERFORM pg_temp.as_user(p_u);
  EXECUTE 'SET LOCAL ROLE authenticated';
  BEGIN
    PERFORM public.process_sale(p_id => p_id, p_shop_id => NULL,
      p_items => jsonb_build_array(jsonb_build_object('id', p_prod, 'quantity', 1, 'name', 'x', 'rate', 30)),
      p_total_amount => 30, p_payment_method => 'CASH', p_payment_status => 'PAID',
      p_date => to_char(now() AT TIME ZONE 'Asia/Kolkata', 'YYYY-MM-DD'),
      p_user_id => p_u::uuid, p_tenant_id => p_t);
  EXCEPTION WHEN OTHERS THEN err := SQLERRM; END;
  EXECUTE 'RESET ROLE';
  RETURN err;
END $$;

DO $t$
DECLARE
  tag text := substr(md5(gen_random_uuid()::text), 1, 6);
  k text := 'OFF' || tag || '-';
  ta uuid := gen_random_uuid(); w uuid := gen_random_uuid();
  oa text := gen_random_uuid()::text; si text := gen_random_uuid()::text; sd text := gen_random_uuid()::text;
  sw text := gen_random_uuid()::text; sl text := gen_random_uuid()::text; sn text := gen_random_uuid()::text;
  ga text := gen_random_uuid()::text;
  d text := to_char(now() AT TIME ZONE 'Asia/Kolkata', 'YYYY-MM-DD');
  j jsonb; err text; n int; want int;
  ok text[] := '{}';
BEGIN
  ALTER TABLE public.users DROP CONSTRAINT IF EXISTS users_status_allowed;  -- 20270248: this test stores other spellings; rolled back
  INSERT INTO public.tenants (id, name, slug, plan, plan_paid_until)
  VALUES (ta, 'Off test ' || k, lower('off-test-' || k), 'ENTERPRISE', now() + interval '30 days');
  INSERT INTO public.users (id, name, tenant_id, roles, status) VALUES
    (oa, 'owner', ta, ARRAY['OWNER'], 'ACTIVE'),
    (si, 'staff off', ta, ARRAY['STAFF'], 'ACTIVE'),
    (sd, 'staff removed', ta, ARRAY['STAFF'], 'ACTIVE'),
    (sw, 'staff odd', ta, ARRAY['STAFF'], 'ACTIVE'),
    (sl, 'staff leave', ta, ARRAY['STAFF'], 'ON_LEAVE'),
    (sn, 'staff null', ta, ARRAY['STAFF'], NULL),
    (ga, 'admin', ta, ARRAY['GLOBAL_ADMIN'], 'ACTIVE');
  INSERT INTO public.business_profile (id, tenant_id, tax_mode) VALUES (k || 'BP', ta, 'NONE');
  INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance, is_default) VALUES (k || 'CASH', ta, 'Cash', 'CASH', 0, true);
  INSERT INTO public.inventory_locations (id, tenant_id, name, type) VALUES (w, ta, 'W', 'WAREHOUSE');
  INSERT INTO public.products (id, tenant_id, name, "costPrice", "sellingPrice", "taxRate", tax_rate) VALUES (k || 'P1', ta, 'item', 10, 30, 0, 0);
  INSERT INTO public.inventory_balances (location_id, product_id, quantity, tenant_id) VALUES (w, k || 'P1', 100, ta);
  INSERT INTO public.suppliers (id, tenant_id, name) VALUES (k || 'SUP', ta, 'supplier');
  INSERT INTO public.clients (id, tenant_id, name) VALUES (k || 'CL', ta, 'client');

  -- the owner's bill (used by edit_sale / settle_sale_payment)
  err := pg_temp.sell(oa, ta, k || 'S0', k || 'P1');
  IF err IS NOT NULL THEN RAISE EXCEPTION 'FAIL setup: owner sale refused: %', err; END IF;

  -- before: the staff logins all see the shop
  j := pg_temp.sees(si);
  IF (j->>'tenant')::uuid IS DISTINCT FROM ta OR (j->>'sales')::int < 1 THEN RAISE EXCEPTION 'FAIL setup: active staff sees %', j; END IF;

  UPDATE public.users SET status = 'INACTIVE' WHERE id = si;
  UPDATE public.users SET deleted_at = now() WHERE id = sd;
  UPDATE public.users SET status = ' inactive ' WHERE id = sw;
  UPDATE public.users SET status = 'INACTIVE' WHERE id = ga;

  -- o1
  j := pg_temp.sees(si);
  IF j->>'tenant' IS NOT NULL
     OR (j->>'member')::boolean OR (j->>'admin')::boolean OR (j->>'gadmin')::boolean OR (j->>'daybook')::boolean
     OR (j->>'inv')::boolean OR (j->>'users')::boolean OR (j->>'settings')::boolean OR (j->>'payroll')::boolean
     OR (j->>'may_sales')::boolean
     OR (j->>'sales')::int <> 0 OR (j->>'products')::int <> 0 OR (j->>'clients')::int <> 0 OR (j->>'tenants')::int <> 0 THEN
    RAISE EXCEPTION 'FAIL o1: an off login still sees %', j;
  END IF;
  ok := ok || 'o1 off login: no shop, helpers false, 0 rows'::text;

  -- o2
  PERFORM pg_temp.as_user(si);
  EXECUTE 'SET LOCAL ROLE authenticated';
  err := NULL;
  BEGIN
    INSERT INTO public.clients (id, tenant_id, name) VALUES (k || 'CL2', ta, 'sneaky');
  EXCEPTION WHEN OTHERS THEN err := SQLERRM; END;
  UPDATE public.products SET "sellingPrice" = 1 WHERE id = k || 'P1';
  GET DIAGNOSTICS n = ROW_COUNT;
  EXECUTE 'RESET ROLE';
  IF err IS NULL OR n <> 0 OR EXISTS (SELECT 1 FROM public.clients WHERE id = k || 'CL2')
     OR (SELECT "sellingPrice" FROM public.products WHERE id = k || 'P1') <> 30 THEN
    RAISE EXCEPTION 'FAIL o2: insert error %, rows updated %', err, n;
  END IF;
  ok := ok || 'o2 off login: insert refused, update touches 0 rows'::text;

  -- o3 process_sale
  err := pg_temp.sell(si, ta, k || 'S1', k || 'P1');
  IF err IS NULL OR EXISTS (SELECT 1 FROM public.sales WHERE id = k || 'S1') THEN
    RAISE EXCEPTION 'FAIL o3: process_sale by an off login: error %', err;
  END IF;
  -- edit_sale
  PERFORM pg_temp.as_user(si);
  EXECUTE 'SET LOCAL ROLE authenticated';
  err := NULL;
  BEGIN
    PERFORM public.edit_sale(p_id => k || 'S0',
      p_items => jsonb_build_array(jsonb_build_object('id', k || 'P1', 'quantity', 1, 'name', 'x', 'rate', 1)),
      p_total_amount => 1, p_payment_method => 'CASH', p_payment_status => 'PAID', p_paid_amount => 1, p_date => d,
      p_shop_id => NULL, p_user_id => si::uuid, p_tenant_id => ta);
  EXCEPTION WHEN OTHERS THEN err := SQLERRM; END;
  EXECUTE 'RESET ROLE';
  IF err IS NULL OR (SELECT "totalAmount" FROM public.sales WHERE id = k || 'S0') <> 30 THEN
    RAISE EXCEPTION 'FAIL o3: edit_sale by an off login: error %', err;
  END IF;
  -- process_purchase
  PERFORM pg_temp.as_user(si);
  EXECUTE 'SET LOCAL ROLE authenticated';
  err := NULL;
  BEGIN
    PERFORM public.process_purchase(p_id => k || 'PU1', p_product_id => k || 'P1', p_quantity => 5, p_total_amount => 50,
      p_supplier_id => k || 'SUP', p_payment_type => 'CASH', p_date => d, p_notes => NULL,
      p_user_id => si, p_location_id => NULL, p_tenant_id => ta);
  EXCEPTION WHEN OTHERS THEN err := SQLERRM; END;
  EXECUTE 'RESET ROLE';
  IF err IS NULL OR EXISTS (SELECT 1 FROM public.purchases WHERE id = k || 'PU1') THEN
    RAISE EXCEPTION 'FAIL o3: process_purchase by an off login: error %', err;
  END IF;
  -- settle_client_payment (open RPC)
  PERFORM pg_temp.as_user(si);
  EXECUTE 'SET LOCAL ROLE authenticated';
  err := NULL;
  BEGIN
    PERFORM public.settle_client_payment(k || 'PAY1', ta, k || 'CL', 10, current_date, 'CASH', NULL, si, NULL);
  EXCEPTION WHEN OTHERS THEN err := SQLERRM; END;
  EXECUTE 'RESET ROLE';
  IF err IS NULL OR EXISTS (SELECT 1 FROM public.client_payments WHERE id = k || 'PAY1') THEN
    RAISE EXCEPTION 'FAIL o3: settle_client_payment by an off login: error %', err;
  END IF;
  -- settle_sale_payment (open RPC)
  PERFORM pg_temp.as_user(si);
  EXECUTE 'SET LOCAL ROLE authenticated';
  err := NULL;
  BEGIN
    PERFORM public.settle_sale_payment(k || 'S0', 5, ta, 'CASH', current_date, k || 'OP1');
  EXCEPTION WHEN OTHERS THEN err := SQLERRM; END;
  EXECUTE 'RESET ROLE';
  IF err IS NULL THEN
    RAISE EXCEPTION 'FAIL o3: settle_sale_payment by an off login was not refused';
  END IF;
  ok := ok || 'o3 off login: process_sale, edit_sale, process_purchase, settle_client_payment, settle_sale_payment refused'::text;

  -- o4
  j := pg_temp.sees(sd);
  err := pg_temp.sell(sd, ta, k || 'S2', k || 'P1');
  IF j->>'tenant' IS NOT NULL OR (j->>'sales')::int <> 0 OR err IS NULL OR EXISTS (SELECT 1 FROM public.sales WHERE id = k || 'S2') THEN
    RAISE EXCEPTION 'FAIL o4: removed login sees % / sale error %', j, err;
  END IF;
  ok := ok || 'o4 removed login: no shop, 0 rows, sale refused'::text;

  -- o5
  j := pg_temp.sees(sw);
  IF j->>'tenant' IS NOT NULL OR (j->>'sales')::int <> 0 THEN RAISE EXCEPTION 'FAIL o5: '' inactive '' login sees %', j; END IF;
  ok := ok || 'o5 '' inactive '' (spacing, case) is off'::text;

  -- o6
  j := pg_temp.sees(oa);
  IF (j->>'tenant')::uuid IS DISTINCT FROM ta OR NOT (j->>'admin')::boolean OR NOT (j->>'users')::boolean
     OR (j->>'sales')::int < 1 OR (j->>'products')::int <> 1 THEN
    RAISE EXCEPTION 'FAIL o6: owner sees %', j;
  END IF;
  IF pg_temp.sell(oa, ta, k || 'S3', k || 'P1') IS NOT NULL THEN RAISE EXCEPTION 'FAIL o6: owner sale refused'; END IF;
  FOR j IN SELECT pg_temp.sees(x) FROM unnest(ARRAY[sl, sn]) x LOOP
    IF (j->>'tenant')::uuid IS DISTINCT FROM ta OR NOT (j->>'member')::boolean OR (j->>'sales')::int < 1 THEN
      RAISE EXCEPTION 'FAIL o6: ON_LEAVE / NULL status login sees %', j;
    END IF;
  END LOOP;
  IF pg_temp.sell(sn, ta, k || 'S4', k || 'P1') IS NOT NULL THEN RAISE EXCEPTION 'FAIL o6: NULL-status staff sale refused'; END IF;
  ok := ok || 'o6 owner, ON_LEAVE and NULL-status logins unchanged (read + sell)'::text;

  -- o7
  UPDATE public.users SET status = 'ACTIVE' WHERE id = si;
  j := pg_temp.sees(si);
  err := pg_temp.sell(si, ta, k || 'S5', k || 'P1');
  IF (j->>'tenant')::uuid IS DISTINCT FROM ta OR (j->>'sales')::int < 1 OR err IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL o7: re-activated login sees % / sale error %', j, err;
  END IF;
  UPDATE public.users SET deleted_at = NULL WHERE id = sd;
  IF (pg_temp.sees(sd)->>'tenant')::uuid IS DISTINCT FROM ta THEN RAISE EXCEPTION 'FAIL o7: restored login has no shop'; END IF;
  ok := ok || 'o7 re-activation restores access at once'::text;

  -- o8
  IF (pg_temp.sees(ga)->>'gadmin')::boolean THEN RAISE EXCEPTION 'FAIL o8: switched-off global admin still global admin'; END IF;
  UPDATE public.users SET status = 'ACTIVE' WHERE id = ga;
  j := pg_temp.sees(ga);
  IF NOT (j->>'gadmin')::boolean OR (j->>'tenants')::int < 2 THEN RAISE EXCEPTION 'FAIL o8: active global admin sees %', j; END IF;
  ok := ok || 'o8 global admin: active keeps platform access, off loses it'::text;


  -- o11 (the owner is switched off for this check only)
  UPDATE public.users SET status = 'INACTIVE' WHERE id = oa;
  PERFORM pg_temp.as_user(oa);
  err := NULL;
  BEGIN PERFORM public._assert_shop_owner(ta); EXCEPTION WHEN OTHERS THEN err := SQLERRM; END;
  IF err IS NULL THEN RAISE EXCEPTION 'FAIL o11: off owner passes the backup/restore owner check'; END IF;
  IF to_regproc('public.set_till_pin') IS NOT NULL THEN
    err := NULL;
    BEGIN PERFORM public.set_till_pin(ta, oa, '4821', true); EXCEPTION WHEN OTHERS THEN err := SQLERRM; END;
    IF err IS NULL THEN RAISE EXCEPTION 'FAIL o11: off owner set a till PIN'; END IF;
  END IF;
  UPDATE public.users SET status = 'ACTIVE' WHERE id = oa;
  PERFORM public._assert_shop_owner(ta);
  ok := ok || 'o11 off owner: backup/restore owner check and till PIN (where it exists) refused; re-activated owner passes'::text;

  -- o9
  PERFORM pg_temp.no_user();
  IF public.current_tenant_id() IS NOT NULL OR public.is_global_admin() THEN RAISE EXCEPTION 'FAIL o9: no-user helpers changed'; END IF;
  INSERT INTO public.clients (id, tenant_id, name) VALUES (k || 'CL3', ta, 'from sql');
  ok := ok || 'o9 no signed-in user (service, cron, SQL): unchanged'::text;

  -- o10
  SELECT count(*) INTO n FROM pg_proc p
   WHERE p.pronamespace = 'public'::regnamespace AND p.prosecdef
     AND (length(p.prosrc) - length(replace(p.prosrc, 'off login (20270212)', ''))) = length('off login (20270212)')
     AND p.proname IN ('current_tenant_id', 'is_global_admin', 'is_tenant_admin', 'is_tenant_member',
       'is_admin', 'is_admin_safe', 'is_staff', 'can_manage_users', 'can_write_daybook',
       'can_write_inventory', 'can_edit_settings', 'can_edit_payroll', 'caller_may', '_till_caller_can_manage',
       '_assert_shop_owner', 'set_till_pin', 'clear_till_pin', 'pass_flags_list', 'set_shop_setting');
  -- only the three till PIN functions may be missing
  want := 16 + (SELECT count(*) FROM unnest(ARRAY['_till_caller_can_manage', 'set_till_pin', 'clear_till_pin']) x
                 WHERE to_regproc('public.' || x) IS NOT NULL);
  IF n <> want THEN RAISE EXCEPTION 'FAIL o10: % of % functions carry the rule once', n, want; END IF;
  SELECT count(*) INTO n FROM pg_proc p
   WHERE p.pronamespace = 'public'::regnamespace
     AND ((p.proname IN ('is_admin', 'is_admin_safe', 'is_staff') AND p.provolatile <> 'v')
       OR (p.proname IN ('current_tenant_id', 'is_global_admin', 'is_tenant_admin', 'is_tenant_member', 'can_manage_users',
            'can_write_daybook', 'can_write_inventory', 'can_edit_settings', 'can_edit_payroll', 'caller_may', '_till_caller_can_manage')
           AND p.provolatile <> 's'));
  IF n <> 0 THEN RAISE EXCEPTION 'FAIL o10: % helpers changed volatility', n; END IF;
  ok := ok || format('o10 %s functions: rule once, SECURITY DEFINER, volatility as before', want);

  RAISE EXCEPTION 'ALL OK (rolled back): %', array_to_string(ok, ' | ');
END $t$;
