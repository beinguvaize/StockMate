-- ==============================================================
-- Undo 20270205_definer_functions_fixed_search_path
-- ==============================================================
-- Takes the search_path setting off the 30 SECURITY DEFINER functions that
-- 20270205 set it on (RESET search_path), after checking each still has the
-- value 20270205 gave it. Bodies, owners, grants untouched. Writes no data.
-- Run only with the owner's yes.

DO $undo$
DECLARE
  r record;
  v_oid oid;
BEGIN
  CREATE TEMP TABLE _sp_undo (sig text, target text) ON COMMIT DROP;
  INSERT INTO _sp_undo VALUES
    ('public._fifo_replay_client_payments(uuid,text)', 'public'),
    ('public._recalc_outstanding_for_client(uuid,text)', 'public'),
    ('public._trg_payments_recalc_outstanding()', 'public'),
    ('public.adjust_inventory_atomic(text,uuid,numeric,text,text,uuid,text,text,text,boolean,numeric,text)', 'public'),
    ('public.apply_client_balance_delta(text,numeric,uuid)', 'public'),
    ('public.apply_product_stock_delta(text,numeric,uuid)', 'public'),
    ('public.audit_outstanding_drift(numeric)', 'public'),
    ('public.auto_create_vehicle_inventory_location()', 'public'),
    ('public.complete_production_order(uuid,uuid)', 'public'),
    ('public.create_staff_account(text,text,text[],text,uuid)', 'public, extensions'),
    ('public.dispatch_sale(text,uuid)', 'public'),
    ('public.dispatch_vehicle_route(text,text,text,numeric,jsonb,jsonb,uuid,text,numeric,text)', 'public'),
    ('public.edit_sale(text,jsonb,numeric,text,text,numeric,text,text,uuid,uuid,boolean,numeric)', 'public'),
    ('public.generate_due_recurring_invoices()', 'public'),
    ('public.get_dashboard_kpis(uuid,text)', 'public'),
    ('public.get_gl_balances(uuid)', 'public'),
    ('public.get_pl_ranged(uuid,date,date)', 'public'),
    ('public.lock_van_opening_stock(text,text,uuid)', 'public'),
    ('public.process_sales_return(text,uuid,text,text,text,text,jsonb,numeric,text,date,numeric,text)', 'public'),
    ('public.recompute_client_outstanding(uuid,text)', 'public'),
    ('public.reconcile_vehicle_route(text,numeric,jsonb,numeric,uuid)', 'public'),
    ('public.record_platform_error(uuid,uuid,text,text,text,text,text,text,text,text)', 'public'),
    ('public.record_van_damage(text,text,numeric,text,text,text,uuid,text)', 'public'),
    ('public.reverse_sales_return(text,uuid)', 'public'),
    ('public.seed_tenant_chart_of_accounts()', 'public'),
    ('public.set_invoice_delivery(text,boolean,uuid)', 'public'),
    ('public.soft_delete_row()', 'public'),
    ('public.submit_van_eod(text,text,uuid,jsonb)', 'public'),
    ('public.sync_product_stock_sum()', 'public'),
    ('public.unvoid_sale(text,numeric,uuid)', 'public');
  FOR r IN SELECT * FROM _sp_undo LOOP
    v_oid := to_regprocedure(r.sig);
    IF v_oid IS NULL THEN
      RAISE EXCEPTION '% does not exist; nothing changed', r.sig;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_proc p, unnest(p.proconfig) c WHERE p.oid = v_oid AND c = 'search_path=' || r.target) THEN
      RAISE EXCEPTION '% does not have search_path=% (has %); nothing changed',
        r.sig, r.target, (SELECT proconfig::text FROM pg_proc WHERE oid = v_oid);
    END IF;
  END LOOP;
  FOR r IN SELECT * FROM _sp_undo LOOP
    EXECUTE format('ALTER FUNCTION %s RESET search_path', to_regprocedure(r.sig)::regprocedure);
  END LOOP;
END $undo$;

NOTIFY pgrst, 'reload schema';
