-- Production's access state for the objects 20270131_close_access_holes.sql
-- changes, as read from production (read-only) on 6 Dec 2026, for the rules
-- harness (scripts/rules-db, branch tauri-spike). Throwaway database only.
--
-- Load it after client_roles.sql in BOTH modes (captured and --migrated), so
-- the "captured" fixtures in this folder show each hole open and the
-- "migrated" ones show it closed. It replaces the harness's one approximate
-- tenant policy on client_payments and supplier_payments with production's
-- real per-command policies, creates the functions the capture lacks with
-- their exact production text (pg_get_functiondef md5s match production,
-- which 20270131's own pre-check verifies), gives them production's grants,
-- and creates the nine snapshot tables empty, RLS off, granted to every
-- client role, as production has them (one dummy row so a read can be seen).

-- Supabase's service_role bypasses RLS (pg_roles.rolbypassrls, read 6 Dec 2026);
-- client_roles.sql does not copy that, and a table with RLS on and no policy
-- would otherwise look empty to the service key here and not on production.
ALTER ROLE service_role BYPASSRLS;

CREATE OR REPLACE FUNCTION public.is_tenant_admin()
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  SELECT EXISTS (
    SELECT 1 FROM public.users
     WHERE id = (auth.uid())::text
       AND (roles @> ARRAY['OWNER']::text[] OR roles @> ARRAY['GLOBAL_ADMIN']::text[])
  );
$function$;

CREATE OR REPLACE FUNCTION public.schema_signature()
 RETURNS TABLE(entry text)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  SELECT format('col:%s.%s %s', c.table_name, c.column_name, c.data_type)
    FROM information_schema.columns c WHERE c.table_schema = 'public'
  UNION ALL
  SELECT format('fn:%s(%s)', p.proname, pg_get_function_identity_arguments(p.oid))
    FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
   WHERE n.nspname = 'public'
  ORDER BY 1;
$function$;

CREATE OR REPLACE FUNCTION public.audit_function_overloads()
 RETURNS TABLE(function_name text, overload_count bigint, signatures text)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  SELECT p.proname::text, COUNT(*),
         string_agg(pg_get_function_identity_arguments(p.oid), ' || ' ORDER BY p.oid)
    FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
   WHERE n.nspname = 'public'
     AND p.prorettype <> 'pg_catalog.trigger'::regtype
   GROUP BY p.proname HAVING COUNT(*) > 1;
$function$;

CREATE OR REPLACE FUNCTION public.dispatch_sale(p_sale_id text, p_user_id uuid DEFAULT NULL::uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
DECLARE
  v_sale           RECORD;
  item             RECORD;
  v_source_location UUID;
BEGIN
  SELECT * INTO v_sale FROM public.sales WHERE id = p_sale_id LIMIT 1;

  IF v_sale IS NULL THEN
    RAISE EXCEPTION 'Sale not found: %', p_sale_id;
  END IF;

  IF v_sale.fulfillment_status != 'PENDING_DISPATCH' THEN
    RAISE EXCEPTION 'Sale % is not pending dispatch (status: %)', p_sale_id, v_sale.fulfillment_status;
  END IF;

  SELECT id INTO v_source_location
  FROM public.inventory_locations
  WHERE tenant_id = v_sale.tenant_id AND type = 'WAREHOUSE'
  ORDER BY created_at ASC NULLS LAST LIMIT 1;

  FOR item IN SELECT * FROM jsonb_to_recordset(v_sale.items) AS x(id TEXT, quantity NUMERIC, name TEXT) LOOP
    INSERT INTO public.inventory_balances (location_id, product_id, quantity, tenant_id)
    VALUES (v_source_location, item.id, 0, v_sale.tenant_id)
    ON CONFLICT (location_id, product_id, tenant_id) DO NOTHING;

    UPDATE public.inventory_balances
    SET quantity = GREATEST(0, quantity - item.quantity), updated_at = NOW()
    WHERE location_id = v_source_location AND product_id = item.id AND tenant_id = v_sale.tenant_id;

    -- products.stock is derived from inventory_balances by trg_sync_product_stock; a second writer here double-counted the movement.

    INSERT INTO public.movement_log (id, date, product_id, product_name, type, quantity, reason, user_id, tenant_id)
    VALUES (
      gen_random_uuid()::text, to_char(NOW(),'YYYY-MM-DD'), item.id, item.name,
      'OUT', item.quantity, 'Dispatched: ' || p_sale_id, p_user_id, v_sale.tenant_id
    );
  END LOOP;

  UPDATE public.sales SET fulfillment_status = 'DISPATCHED' WHERE id = p_sale_id;
END;
$function$;

CREATE OR REPLACE FUNCTION public.enqueue_irn_request(p_invoice_id text, p_user_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE v_tenant_id uuid; v_invoice record; v_existing record; v_job_id text;
BEGIN
  SELECT tenant_id INTO v_tenant_id FROM public.users WHERE id = p_user_id::text LIMIT 1;
  IF v_tenant_id IS NULL THEN RAISE EXCEPTION 'User has no tenant'; END IF;
  SELECT * INTO v_invoice FROM public.invoices WHERE id = p_invoice_id AND tenant_id = v_tenant_id LIMIT 1;
  IF NOT FOUND THEN RAISE EXCEPTION 'Invoice % not found', p_invoice_id; END IF;
  SELECT * INTO v_existing FROM public.e_invoice_irn
    WHERE invoice_id = p_invoice_id AND status IN ('PENDING','PROCESSING','SUCCESS')
    ORDER BY created_at DESC LIMIT 1;
  IF FOUND THEN
    RETURN jsonb_build_object('id', v_existing.id, 'status', v_existing.status, 'already_existed', true);
  END IF;
  v_job_id := 'IRN-' || REPLACE(gen_random_uuid()::text,'-','');
  INSERT INTO public.e_invoice_irn (id, tenant_id, invoice_id, status, next_attempt_at, request_payload)
  VALUES (v_job_id, v_tenant_id, p_invoice_id, 'PENDING', now(),
    jsonb_build_object('invoice_id', v_invoice.id, 'invoice_number', v_invoice.invoice_number,
      'invoice_date', v_invoice.invoice_date, 'grand_total', v_invoice.grand_total,
      'taxable_amount', v_invoice.taxable_amount, 'items', v_invoice.items,
      'client_id', v_invoice.client_id, 'client_name', v_invoice.client_name));
  UPDATE public.invoices SET irn_status='PENDING' WHERE id=p_invoice_id;
  RETURN jsonb_build_object('id', v_job_id, 'status', 'PENDING', 'already_existed', false);
END; $function$;

-- production grants on all five: PUBLIC, postgres, anon, authenticated, service_role
DO $g$
DECLARE f text;
BEGIN
  FOREACH f IN ARRAY ARRAY['public.is_tenant_admin()', 'public.schema_signature()',
                           'public.audit_function_overloads()', 'public.dispatch_sale(text, uuid)',
                           'public.enqueue_irn_request(text, uuid)'] LOOP
    EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO PUBLIC, anon, authenticated, service_role', f);
  END LOOP;
END
$g$;

-- production's policies on the two payment tables (pg_policies, 6 Dec 2026)
DROP POLICY IF EXISTS harness_tenant ON public.client_payments;
DROP POLICY IF EXISTS harness_tenant ON public.supplier_payments;
ALTER TABLE public.client_payments ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.supplier_payments ENABLE ROW LEVEL SECURITY;
CREATE POLICY tenant_select ON public.client_payments FOR SELECT
  USING ((tenant_id = (SELECT current_tenant_id())) OR (SELECT is_global_admin()));
CREATE POLICY tenant_insert ON public.client_payments FOR INSERT
  WITH CHECK (true);
CREATE POLICY tenant_update ON public.client_payments FOR UPDATE
  USING ((tenant_id = (SELECT current_tenant_id())) OR (SELECT is_global_admin()));
CREATE POLICY tenant_delete ON public.client_payments FOR DELETE
  USING (((tenant_id = (SELECT current_tenant_id())) AND (SELECT is_tenant_admin())) OR (SELECT is_global_admin()));
CREATE POLICY tenant_select ON public.supplier_payments FOR SELECT
  USING ((tenant_id = (SELECT current_tenant_id())) OR (SELECT is_global_admin()));
CREATE POLICY tenant_insert ON public.supplier_payments FOR INSERT
  WITH CHECK ((tenant_id = (SELECT current_tenant_id())) OR (SELECT is_global_admin()));
CREATE POLICY tenant_update ON public.supplier_payments FOR UPDATE
  USING ((tenant_id = (SELECT current_tenant_id())) OR (SELECT is_global_admin()));
CREATE POLICY tenant_delete ON public.supplier_payments FOR DELETE
  USING ((tenant_id = (SELECT current_tenant_id())) OR (SELECT is_global_admin()));

-- the nine snapshot tables: production's columns, RLS off, every client role granted
CREATE TABLE public._phase5_sales_items_snapshot (id text, tenant_id uuid, items jsonb, "totalAmount" numeric, "totalCogs" numeric, date text, deleted_at timestamp with time zone, snapshot_taken_at timestamp with time zone);
CREATE TABLE public._gst_none_gl_snapshot (id uuid, tenant_id uuid, journal_id uuid, account_id uuid, debit numeric(15,2), credit numeric(15,2), created_at timestamp with time zone, updated_at timestamp with time zone, deleted_at timestamp with time zone, reference_type text, reference_id text, snapshot_taken_at timestamp with time zone);
CREATE TABLE public._voided_sale_gl_snapshot (id uuid, tenant_id uuid, journal_id uuid, account_id uuid, debit numeric(15,2), credit numeric(15,2), created_at timestamp with time zone, updated_at timestamp with time zone, deleted_at timestamp with time zone, reference_type text, reference_id text, j_tenant uuid, snapshot_taken_at timestamp with time zone);
CREATE TABLE public._return_cogs_gl_snapshot (id uuid, tenant_id uuid, journal_id uuid, account_id uuid, debit numeric(15,2), credit numeric(15,2), created_at timestamp with time zone, updated_at timestamp with time zone, deleted_at timestamp with time zone, reference_type text, reference_id text, snapshot_taken_at timestamp with time zone);
CREATE TABLE public._orphan_journal_snapshot (id uuid, tenant_id uuid, journal_id uuid, account_id uuid, debit numeric(15,2), credit numeric(15,2), created_at timestamp with time zone, updated_at timestamp with time zone, deleted_at timestamp with time zone, reference_type text, reference_id text, j_tenant uuid, j_date timestamp with time zone, snapshot_taken_at timestamp with time zone);
CREATE TABLE public._phase5b_snapshot (id text, tenant_id uuid, items jsonb, "totalAmount" numeric, "totalCogs" numeric, date text, status text, "paymentStatus" text, voided_at timestamp with time zone, deleted_at timestamp with time zone, snapshot_taken_at timestamp with time zone);
CREATE TABLE public._phase5b_lines_snapshot (id uuid, tenant_id uuid, sale_id text, line_no integer, product_id text, product_name text, hsn_code text, quantity numeric, rate numeric, tax_rate numeric, cess_rate numeric, line_total numeric, created_at timestamp with time zone, updated_at timestamp with time zone, deleted_at timestamp with time zone, discount numeric, unit text, sell_unit_name text, sell_qty numeric, sell_unit_price numeric, snapshot_taken_at timestamp with time zone);
CREATE TABLE public._phase5b_fn_snapshot (taken_at timestamp with time zone, proname text, args text, prosrc text);
CREATE TABLE public._replay_guard_snapshot (taken_at timestamp with time zone, proname text, args text, prosrc text);
DO $s$
DECLARE t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['_phase5_sales_items_snapshot', '_gst_none_gl_snapshot', '_voided_sale_gl_snapshot',
                           '_return_cogs_gl_snapshot', '_orphan_journal_snapshot', '_phase5b_snapshot',
                           '_phase5b_lines_snapshot', '_phase5b_fn_snapshot', '_replay_guard_snapshot'] LOOP
    EXECUTE format('ALTER TABLE public.%I DISABLE ROW LEVEL SECURITY', t);
    EXECUTE format('GRANT ALL ON TABLE public.%I TO anon, authenticated, service_role', t);
  END LOOP;
END
$s$;
INSERT INTO public._phase5b_snapshot (id, tenant_id, "totalAmount") VALUES ('S-SNAP', '11111111-1111-4111-8111-111111111111', 1);

-- harness helper: how many rows of a table the caller can see (a client read)
CREATE OR REPLACE FUNCTION harness.count_rows(p_table text) RETURNS bigint
LANGUAGE plpgsql AS $$
DECLARE n bigint;
BEGIN
  EXECUTE format('SELECT count(*) FROM public.%I', p_table) INTO n;
  RETURN n;
END $$;
GRANT EXECUTE ON FUNCTION harness.count_rows(text) TO anon, authenticated, service_role;
SELECT 'production access state (20270131 prelude) loaded';
