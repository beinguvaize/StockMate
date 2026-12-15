-- ============================================================================
-- Every SECURITY DEFINER function in public gets a fixed search_path
-- ============================================================================
--
-- Settings only: ALTER FUNCTION ... SET search_path. Bodies, signatures,
-- owners, grants, SECURITY DEFINER and volatility are unchanged (checked
-- after), so md5(prosrc) does not change.
--
-- Why. A SECURITY DEFINER function with no search_path setting resolves
-- every unqualified name through the CALLER's search_path while running
-- with the owner's (postgres) rights. Whoever can set their own search_path
-- could put an object of theirs ahead of public and have it run as
-- postgres. The house convention, used by 204 of the 234 DEFINER functions
-- in public on production, is search_path=public.
--
-- On production (15 Dec 2026) these 30 had no search_path. Each body was
-- read for unqualified names that live outside public and pg_catalog
-- (functions of every other schema: extensions, auth, storage, vault, net,
-- cron, graphql...; tables and views of every other schema). Only one has
-- any: create_staff_account calls crypt() and gen_salt() from pgcrypto,
-- which lives in schema extensions, so it gets search_path=public,
-- extensions. The other 29 use only public objects, pg_catalog built-ins and
-- schema-qualified names (auth.uid(), auth.users, ...) and get
-- search_path=public. No function in public without a search_path calls an
-- extensions function unqualified either, so the functions these 30 call
-- resolve as before.
--
-- Each function must still have the body production had on 15 Dec 2026
-- (prosrc md5 below) and no search_path; otherwise this refuses and changes
-- nothing. Re-running is a no-op (a function already on the target is
-- skipped).
--
-- Undo: supabase/tests/definer_functions_fixed_search_path_undo.sql
-- ============================================================================

DO $sp$
DECLARE
  r record;
  v_oid oid;
  v_before text;
  v_after text;
  v_target text;
BEGIN
  CREATE TEMP TABLE _sp20270205 (sig text, md5 text, target text) ON COMMIT DROP;
  INSERT INTO _sp20270205 VALUES
    ('public._fifo_replay_client_payments(uuid,text)', 'e5691161f3280abd21b93e717da95030', 'public'),
    ('public._recalc_outstanding_for_client(uuid,text)', '1bc22ac417ff0bdff6192051dc442c14', 'public'),
    ('public._trg_payments_recalc_outstanding()', '3985fab518841e824fcf2df00b56d4d2', 'public'),
    ('public.adjust_inventory_atomic(text,uuid,numeric,text,text,uuid,text,text,text,boolean,numeric,text)', '603a93e007941efeb32a435981d6771d', 'public'),
    ('public.apply_client_balance_delta(text,numeric,uuid)', 'ff1845d97863da1ddfc69024af762dfe', 'public'),
    ('public.apply_product_stock_delta(text,numeric,uuid)', '3dc03274555b9f73e77ed85c4859d330', 'public'),
    ('public.audit_outstanding_drift(numeric)', '4b3a8c2b61b1abd9763973020585f59e', 'public'),
    ('public.auto_create_vehicle_inventory_location()', '0e4d912e7a0644d6980b602fd18b70ff', 'public'),
    ('public.complete_production_order(uuid,uuid)', '6f57bd910b4cdae15e6869403aaddf43', 'public'),
    ('public.create_staff_account(text,text,text[],text,uuid)', '4549b3c50d605f9104fd668b4cca422e', 'public, extensions'),
    ('public.dispatch_sale(text,uuid)', 'dee204add80d7c86af068d26b76ba627', 'public'),
    ('public.dispatch_vehicle_route(text,text,text,numeric,jsonb,jsonb,uuid,text,numeric,text)', '2b1c781b7bad67627a08bb5187774a92', 'public'),
    ('public.edit_sale(text,jsonb,numeric,text,text,numeric,text,text,uuid,uuid,boolean,numeric)', 'b771b462de04c1cc5a77836f500799f8', 'public'),
    ('public.generate_due_recurring_invoices()', 'f1f2e0b049484d7ba9a6582bfe9e4924', 'public'),
    ('public.get_dashboard_kpis(uuid,text)', '721ae9269d07563e56e76064f66ff6b4', 'public'),
    ('public.get_gl_balances(uuid)', '6da2e17942e9b4dbe7eb896d849eed11', 'public'),
    ('public.get_pl_ranged(uuid,date,date)', '26524b8fd84f2de501e2a0e2f6dbfb28', 'public'),
    ('public.lock_van_opening_stock(text,text,uuid)', '31541b89cf46bfb6c0eed0f384c2db60', 'public'),
    ('public.process_sales_return(text,uuid,text,text,text,text,jsonb,numeric,text,date,numeric,text)', '1857d19624c1cc7603fac873f79918d7', 'public'),
    ('public.recompute_client_outstanding(uuid,text)', 'c39d55a1fc2333e93cebe77c8648348a', 'public'),
    ('public.reconcile_vehicle_route(text,numeric,jsonb,numeric,uuid)', '59ce165812a220502a47d3bb1e5b2600', 'public'),
    ('public.record_platform_error(uuid,uuid,text,text,text,text,text,text,text,text)', '808170fb97101d96121ba43f89a8b079', 'public'),
    ('public.record_van_damage(text,text,numeric,text,text,text,uuid,text)', 'a005be41024a12ee058057084605738a', 'public'),
    ('public.reverse_sales_return(text,uuid)', 'f810baeac8c50f1b6851215492699b53', 'public'),
    ('public.seed_tenant_chart_of_accounts()', 'e17dcad3660f978dbfdfc5ff7b53e22c', 'public'),
    ('public.set_invoice_delivery(text,boolean,uuid)', '56512e74371f9d7d283b180b8d416b5e', 'public'),
    ('public.soft_delete_row()', '7c79b90833e84ad81ee87a88ebdc184e', 'public'),
    ('public.submit_van_eod(text,text,uuid,jsonb)', 'c75cdff0f420f5b024ee90bb7241a6ec', 'public'),
    ('public.sync_product_stock_sum()', '1a73bf03177fb50a1bce4f0ba2320716', 'public'),
    ('public.unvoid_sale(text,numeric,uuid)', 'bc595af2d54eba0b6845591b598b6389', 'public');

  -- Refuse before writing anything.
  FOR r IN SELECT * FROM _sp20270205 LOOP
    v_oid := to_regprocedure(r.sig);
    IF v_oid IS NULL THEN
      RAISE EXCEPTION '% does not exist; nothing changed', r.sig;
    END IF;
    IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_oid) <> r.md5 THEN
      RAISE EXCEPTION '% differs from the body production had on 15 Dec 2026 (md5 %); nothing changed',
        r.sig, (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_oid);
    END IF;
    IF NOT (SELECT prosecdef FROM pg_proc WHERE oid = v_oid) THEN
      RAISE EXCEPTION '% is not SECURITY DEFINER; nothing changed', r.sig;
    END IF;
    IF EXISTS (SELECT 1 FROM pg_proc p, unnest(coalesce(p.proconfig, '{}')) c
                WHERE p.oid = v_oid AND c LIKE 'search_path=%' AND c <> 'search_path=' || r.target) THEN
      RAISE EXCEPTION '% already has another search_path (%); nothing changed',
        r.sig, (SELECT proconfig::text FROM pg_proc WHERE oid = v_oid);
    END IF;
  END LOOP;

  FOR r IN SELECT * FROM _sp20270205 LOOP
    v_oid := to_regprocedure(r.sig);
    SELECT md5(prosrc) || '|' || provolatile::text || '|' || prosecdef::text || '|' || pg_get_userbyid(proowner)::text || '|'
           || coalesce((SELECT array_agg(x::text ORDER BY x::text) FROM unnest(proacl) x)::text, '')
      INTO v_before FROM pg_proc WHERE oid = v_oid;
    EXECUTE format('ALTER FUNCTION %s SET search_path = %s', v_oid::regprocedure, r.target);
    SELECT md5(prosrc) || '|' || provolatile::text || '|' || prosecdef::text || '|' || pg_get_userbyid(proowner)::text || '|'
           || coalesce((SELECT array_agg(x::text ORDER BY x::text) FROM unnest(proacl) x)::text, '')
      INTO v_after FROM pg_proc WHERE oid = v_oid;
    IF v_after IS DISTINCT FROM v_before THEN
      RAISE EXCEPTION '%: body, volatility, SECURITY DEFINER, owner or grants changed (% -> %)', r.sig, v_before, v_after;
    END IF;
    SELECT c INTO v_target FROM pg_proc p, unnest(p.proconfig) c WHERE p.oid = v_oid AND c LIKE 'search_path=%';
    IF v_target IS DISTINCT FROM 'search_path=' || r.target THEN
      RAISE EXCEPTION '%: search_path is %, expected %', r.sig, v_target, r.target;
    END IF;
  END LOOP;
END $sp$;

NOTIFY pgrst, 'reload schema';
