-- Production's state, after 20270131, for the objects
-- 20270140_close_access_holes_2.sql changes and the rules harness lacks,
-- read (read-only) from production on 6 Dec 2026. Throwaway database only.
-- Load after prod_access_state.sql, in both modes.
--
-- * complete_appointment and convert_sale_to_invoice: production's exact text
--   (their pg_get_functiondef md5s match production, which 20270140's own
--   pre-check verifies).
-- * The other functions 20270140 changes grants on, where the capture lacks
--   them: production's text, or a stub with production's signature where
--   the body reads tables the harness does not have (marked STUB). Only
--   their grants are tested.
-- * Production's per-command policies on sale_item_serials,
--   sales_return_items and suppliers, in place of the harness's one
--   approximate tenant policy (the RESTRICTIVE plan_gate_* policies on
--   suppliers are left out: has_module_access is not in the harness).
-- * Every function above granted as on production: PUBLIC, anon,
--   authenticated, service_role.

CREATE OR REPLACE FUNCTION public.convert_sale_to_invoice(p_sale_id text, p_user_id uuid, p_client_id text DEFAULT NULL::text, p_client_name text DEFAULT NULL::text, p_gstin text DEFAULT NULL::text, p_address text DEFAULT NULL::text, p_place_of_supply text DEFAULT NULL::text, p_series text DEFAULT 'INV'::text, p_due_days integer DEFAULT 0, p_notes text DEFAULT NULL::text, p_phone text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_tenant_id      uuid;
  v_sale           record;
  v_existing_inv   record;
  v_invoice_id     text;
  v_invoice_number text;
  v_fy             text;
  v_next_num       bigint;
  v_total          numeric;
  v_taxable        numeric;
  v_tax            numeric;
  v_invoice_date   date;
  v_due_date       date;
BEGIN
  IF p_gstin IS NULL OR LENGTH(TRIM(p_gstin)) = 0 THEN
    RAISE EXCEPTION 'GSTIN required to issue a GST tax invoice';
  END IF;
  SELECT tenant_id INTO v_tenant_id FROM public.users WHERE id = p_user_id::text LIMIT 1;
  IF v_tenant_id IS NULL THEN RAISE EXCEPTION 'User has no tenant assignment'; END IF;
  SELECT * INTO v_sale FROM public.sales WHERE id = p_sale_id AND tenant_id = v_tenant_id LIMIT 1;
  IF NOT FOUND THEN RAISE EXCEPTION 'Sale % not found for tenant %', p_sale_id, v_tenant_id; END IF;
  IF v_sale.invoice_id IS NOT NULL THEN
    SELECT * INTO v_existing_inv FROM public.invoices WHERE id = v_sale.invoice_id;
    IF FOUND THEN
      RETURN jsonb_build_object('id', v_existing_inv.id, 'invoice_number', v_existing_inv.invoice_number, 'already_existed', true);
    END IF;
  END IF;
  v_fy       := public.current_indian_fy();
  v_next_num := public.next_invoice_number(v_tenant_id, p_series, v_fy);
  v_invoice_number := p_series || '/' || v_fy || '/' || LPAD(v_next_num::text, 4, '0');
  v_invoice_id     := 'INV-' || REPLACE(v_invoice_number, '/', '-');
  v_total        := COALESCE(v_sale."totalAmount", 0);
  v_taxable      := COALESCE(v_sale.subtotal, v_total);
  v_tax          := COALESCE(v_sale.tax, 0);
  v_invoice_date := COALESCE(NULLIF(v_sale.date, '')::date, CURRENT_DATE);
  v_due_date     := v_invoice_date + (COALESCE(p_due_days, 0) || ' days')::interval;
  INSERT INTO public.invoices (
    id, tenant_id, invoice_number, invoice_date, due_date, date,
    client_id, client_name, client_gstin, client_address, client_phone, place_of_supply,
    sale_id, items, taxable_amount, tax_total, grand_total, paid_amount,
    payment_status, created_at)
  VALUES (
    v_invoice_id, v_tenant_id, v_invoice_number, v_invoice_date, v_due_date, v_invoice_date::timestamptz,
    p_client_id, COALESCE(p_client_name, (v_sale."customerInfo"->>'name')),
    UPPER(TRIM(p_gstin)), p_address, p_phone, p_place_of_supply,
    v_sale.id, v_sale.items, v_taxable, v_tax, v_total,
    COALESCE(v_sale."paidAmount", CASE WHEN v_sale."paymentStatus" = 'PAID' THEN v_total ELSE 0 END),
    COALESCE(v_sale."paymentStatus", 'UNPAID'), now());

  -- Promote sale: back-link + override walk-in customer details with the
  -- real client captured at conversion time. Preserve any existing rich
  -- customerInfo by merging, but force name + gstin + address from form.
  UPDATE public.sales
     SET invoice_id = v_invoice_id,
         "shopId"   = COALESCE(p_client_id, "shopId"),
         "customerInfo" = COALESCE("customerInfo", '{}'::jsonb)
                          || jsonb_strip_nulls(jsonb_build_object(
                               'name',    COALESCE(p_client_name, (v_sale."customerInfo"->>'name')),
                               'gstin',   UPPER(TRIM(p_gstin)),
                               'address', p_address,
                               'phone',   p_phone,
                               'state',   p_place_of_supply
                             ))
   WHERE id = p_sale_id;

  RETURN jsonb_build_object('id', v_invoice_id, 'invoice_number', v_invoice_number, 'already_existed', false);
END; $function$;

CREATE OR REPLACE FUNCTION public.complete_appointment(p_appointment_id uuid, p_user_id uuid, p_payment_method text DEFAULT 'CASH'::text, p_paid_amount numeric DEFAULT NULL::numeric, p_location_id uuid DEFAULT NULL::uuid, p_date text DEFAULT NULL::text)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  a         RECORD;
  v_product RECORD;
  v_base    text;
  v_sale_id text;
  v_items   jsonb;
  v_try     int := 1;
BEGIN
  SELECT * INTO a FROM public.appointments
   WHERE id = p_appointment_id AND deleted_at IS NULL
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Appointment % not found', p_appointment_id;
  END IF;

  IF NOT (public.is_global_admin() OR a.tenant_id = public.current_tenant_id()) THEN
    RAISE EXCEPTION 'Access denied';
  END IF;

  IF a.sale_id IS NOT NULL THEN
    RETURN a.sale_id;
  END IF;

  IF a.service_id IS NULL THEN
    RAISE EXCEPTION 'This appointment has no service to bill.';
  END IF;

  SELECT * INTO v_product FROM public.products
   WHERE id = a.service_id AND tenant_id = a.tenant_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'The service on this appointment no longer exists. Edit the appointment before completing it.';
  END IF;

  v_base := 'APT-' || replace(p_appointment_id::text, '-', '');
  v_sale_id := v_base;
  WHILE EXISTS (SELECT 1 FROM public.sales WHERE id = v_sale_id) LOOP
    v_try := v_try + 1;
    IF v_try > 50 THEN
      RAISE EXCEPTION 'Could not allocate a sale id for appointment %', p_appointment_id;
    END IF;
    v_sale_id := v_base || '-' || v_try;
  END LOOP;

  v_items := jsonb_build_array(jsonb_build_object(
    'id',       a.service_id,
    'quantity', 1,
    'name',     COALESCE(a.service_name, v_product.name),
    'rate',     COALESCE(a.price, 0),
    'taxRate',  COALESCE(v_product."taxRate", 0),
    'cess',     COALESCE(v_product.cess_rate, 0),
    'hsn',      COALESCE(v_product.hsn_code, '')
  ));

  PERFORM public.process_sale(
    p_id             := v_sale_id,
    p_shop_id        := a.client_id,
    p_items          := v_items,
    p_total_amount   := COALESCE(a.price, 0),
    p_payment_method := COALESCE(p_payment_method, 'CASH'),
    p_payment_status := 'PAID',
    p_date           := COALESCE(p_date, to_char(a.start_at AT TIME ZONE 'Asia/Kolkata', 'YYYY-MM-DD')),
    p_user_id        := p_user_id,
    p_location_id    := p_location_id,
    p_tenant_id      := a.tenant_id,
    p_source_app     := 'APPOINTMENT',
    p_paid_amount    := p_paid_amount
  );

  UPDATE public.sales
     SET appointment_id = p_appointment_id
   WHERE id = v_sale_id AND tenant_id = a.tenant_id;

  UPDATE public.appointments
     SET status = 'COMPLETED', sale_id = v_sale_id
   WHERE id = p_appointment_id AND sale_id IS NULL;

  RETURN v_sale_id;
END;
$function$;

CREATE OR REPLACE FUNCTION public.is_admin() RETURNS boolean LANGUAGE sql SECURITY DEFINER SET search_path TO 'public', 'auth' AS $function$
  SELECT EXISTS (SELECT 1 FROM public.users WHERE public.users.id = (auth.uid())::text
    AND (public.users.roles @> '{OWNER}' OR public.users.roles @> '{GLOBAL_ADMIN}'));
$function$;
CREATE OR REPLACE FUNCTION public.is_admin_check() RETURNS boolean LANGUAGE sql SECURITY DEFINER SET search_path TO 'public', 'auth' AS $function$
  SELECT public.is_admin();
$function$;
CREATE OR REPLACE FUNCTION public.is_admin_safe() RETURNS boolean LANGUAGE sql SECURITY DEFINER SET search_path TO 'public', 'auth' AS $function$
  SELECT EXISTS (SELECT 1 FROM public.users WHERE public.users.id = (auth.uid())::text
    AND (public.users.roles @> '{OWNER}' OR public.users.roles @> '{GLOBAL_ADMIN}'));
$function$;
CREATE OR REPLACE FUNCTION public.is_staff() RETURNS boolean LANGUAGE sql SECURITY DEFINER SET search_path TO 'public', 'auth' AS $function$
  SELECT EXISTS (SELECT 1 FROM public.users WHERE public.users.id = (auth.uid())::text
    AND (public.users.roles @> '{STAFF}' OR public.users.roles @> '{GLOBAL_ADMIN}' OR public.users.roles @> '{OWNER}'));
$function$;
CREATE OR REPLACE FUNCTION public.is_tenant_member() RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public', 'auth' AS $function$
  SELECT EXISTS (SELECT 1 FROM public.users WHERE id = (auth.uid())::text);
$function$;
CREATE OR REPLACE FUNCTION public.get_cashier_names(user_ids text[]) RETURNS TABLE(id text, name text, email text)
 LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public' AS $function$
  SELECT u.id, u.name, u.email FROM public.users u
  WHERE u.id = ANY(user_ids) AND (is_global_admin() OR u.tenant_id = current_tenant_id());
$function$;  -- production also matches sales."bookedBy"; not needed for a grant test
-- STUBs (production signature; bodies read tables the harness lacks)
CREATE OR REPLACE FUNCTION public.get_my_tenant_context() RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public' AS $function$
BEGIN RETURN jsonb_build_object('stub', true); END $function$;
CREATE OR REPLACE FUNCTION public.get_my_tenant_plan() RETURNS text LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path TO 'public' AS $function$
BEGIN RETURN 'STUB'; END $function$;
CREATE OR REPLACE FUNCTION public.get_my_effective_plan() RETURNS text LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path TO 'public' AS $function$
BEGIN RETURN 'STUB'; END $function$;
CREATE OR REPLACE FUNCTION public.log_audit_event(p_action text, p_entity_type text, p_entity_id text, p_summary text, p_metadata jsonb DEFAULT '{}'::jsonb)
 RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public', 'auth' AS $function$
BEGIN
  IF current_tenant_id() IS NULL THEN RAISE EXCEPTION 'audit_log: no tenant in session'; END IF;
END $function$;
CREATE OR REPLACE FUNCTION public.run_sale_items_reconciliation() RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public' AS $function$
BEGIN RETURN; END $function$;
CREATE OR REPLACE FUNCTION public.rls_auto_enable() RETURNS event_trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'pg_catalog' AS $function$
BEGIN RETURN; END $function$;

DO $g$
DECLARE f text;
BEGIN
  FOREACH f IN ARRAY ARRAY['public.convert_sale_to_invoice(text,uuid,text,text,text,text,text,text,integer,text,text)',
                           'public.complete_appointment(uuid,uuid,text,numeric,uuid,text)',
                           'public.is_admin()', 'public.is_admin_check()', 'public.is_admin_safe()', 'public.is_staff()',
                           'public.is_tenant_member()', 'public.get_cashier_names(text[])', 'public.get_my_tenant_context()',
                           'public.get_my_tenant_plan()', 'public.get_my_effective_plan()',
                           'public.log_audit_event(text,text,text,text,jsonb)', 'public.run_sale_items_reconciliation()',
                           'public.rls_auto_enable()', 'public.gl_post_sale_row(public.sales)',
                           'public.gl_post_client_payment_row(public.client_payments)',
                           'public.gl_post_purchase_row(public.purchases)',
                           'public.gl_post_sale_receipt_row(public.account_transactions)',
                           'public.gl_post_supplier_payment_row(public.supplier_payments)'] LOOP
    EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO PUBLIC, anon, authenticated, service_role', f);
  END LOOP;
END
$g$;

-- production's per-command policies (pg_policies, 6 Dec 2026)
DO $p$
DECLARE t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['sale_item_serials', 'sales_return_items', 'suppliers'] LOOP
    EXECUTE format('DROP POLICY IF EXISTS harness_tenant ON public.%I', t);
  END LOOP;
END
$p$;
CREATE POLICY sale_item_serials_tenant_select ON public.sale_item_serials FOR SELECT USING ((tenant_id = (SELECT current_tenant_id())) OR (SELECT is_global_admin()));
CREATE POLICY sale_item_serials_tenant_insert ON public.sale_item_serials FOR INSERT WITH CHECK ((tenant_id = (SELECT current_tenant_id())) OR (SELECT is_global_admin()));
CREATE POLICY sale_item_serials_tenant_update ON public.sale_item_serials FOR UPDATE USING ((tenant_id = (SELECT current_tenant_id())) OR (SELECT is_global_admin())) WITH CHECK ((tenant_id = (SELECT current_tenant_id())) OR (SELECT is_global_admin()));
CREATE POLICY sale_item_serials_tenant_delete ON public.sale_item_serials FOR DELETE USING ((tenant_id = (SELECT current_tenant_id())) OR (SELECT is_global_admin()));
CREATE POLICY sales_return_items_tenant_select ON public.sales_return_items FOR SELECT USING ((tenant_id = (SELECT current_tenant_id())) OR (SELECT is_global_admin()));
CREATE POLICY sales_return_items_tenant_insert ON public.sales_return_items FOR INSERT WITH CHECK ((tenant_id = (SELECT current_tenant_id())) OR (SELECT is_global_admin()));
CREATE POLICY sales_return_items_tenant_update ON public.sales_return_items FOR UPDATE USING ((tenant_id = (SELECT current_tenant_id())) OR (SELECT is_global_admin())) WITH CHECK ((tenant_id = (SELECT current_tenant_id())) OR (SELECT is_global_admin()));
CREATE POLICY sales_return_items_tenant_delete ON public.sales_return_items FOR DELETE USING ((tenant_id = (SELECT current_tenant_id())) OR (SELECT is_global_admin()));
CREATE POLICY tenant_select ON public.suppliers FOR SELECT TO authenticated USING ((tenant_id = (SELECT current_tenant_id())) OR (SELECT is_global_admin()));
CREATE POLICY tenant_insert ON public.suppliers FOR INSERT WITH CHECK ((tenant_id = (SELECT current_tenant_id())) OR (SELECT is_global_admin()));
CREATE POLICY tenant_update ON public.suppliers FOR UPDATE USING ((tenant_id = (SELECT current_tenant_id())) OR (SELECT is_global_admin()));
CREATE POLICY tenant_delete ON public.suppliers FOR DELETE USING ((tenant_id = (SELECT current_tenant_id())) OR (SELECT is_global_admin()));
-- harness helper: call gl_post_sale_row on one sale, as the calling role
-- (a row-typed argument cannot be passed through the fixture runner)
CREATE OR REPLACE FUNCTION harness.call_gl_post_sale_row(p_sale_id text) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  PERFORM public.gl_post_sale_row(s) FROM public.sales s WHERE s.id = p_sale_id;
END $$;
GRANT EXECUTE ON FUNCTION harness.call_gl_post_sale_row(text) TO anon, authenticated, service_role;
SELECT 'production access state 2 (20270140 prelude) loaded';
