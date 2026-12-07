-- RESTORE FILE for the dev clean-up of 6 Dec 2026 (DEV tiywdsbaymrnqmlkxupj only).
-- Exact definitions read from dev's catalog immediately before the drops in
-- dev_cleanup_01_old_policies, dev_cleanup_02_realtime_members and
-- dev_cleanup_03_sales_bill_no_trigger. Running a section puts that group back.

-- ── dev_cleanup_01_old_policies: 37 old-name policies ───────────────────────
-- Each had a production-named twin on the same table for the same command
-- (or an ALL policy / all four commands) and the same roles, on dev, at drop time.
CREATE POLICY tenant_bank_accounts ON public.bank_accounts AS PERMISSIVE FOR ALL TO PUBLIC
  USING ((tenant_id = ( SELECT profiles.tenant_id
   FROM profiles
  WHERE (profiles.id = ( SELECT auth.uid() AS uid)))));
CREATE POLICY "bank_transactions tenant_rw" ON public.bank_transactions AS PERMISSIVE FOR ALL TO PUBLIC
  USING ((tenant_id IN ( SELECT users.tenant_id
   FROM users
  WHERE (users.id = (( SELECT auth.uid() AS uid))::text))))
  WITH CHECK ((tenant_id IN ( SELECT users.tenant_id
   FROM users
  WHERE (users.id = (( SELECT auth.uid() AS uid))::text))));
CREATE POLICY tenant_bank_transactions ON public.bank_transactions AS PERMISSIVE FOR ALL TO PUBLIC
  USING ((tenant_id = ( SELECT profiles.tenant_id
   FROM profiles
  WHERE (profiles.id = ( SELECT auth.uid() AS uid)))));
CREATE POLICY tenant_cheques ON public.cheques AS PERMISSIVE FOR ALL TO PUBLIC
  USING ((tenant_id = ( SELECT profiles.tenant_id
   FROM profiles
  WHERE (profiles.id = ( SELECT auth.uid() AS uid)))));
CREATE POLICY tenant_global_admin_insert ON public.client_payments AS PERMISSIVE FOR INSERT TO PUBLIC
  WITH CHECK ((( SELECT is_global_admin() AS is_global_admin) OR (tenant_id = ( SELECT current_tenant_id() AS current_tenant_id))));
CREATE POLICY tenant_dc_items ON public.delivery_challan_items AS PERMISSIVE FOR ALL TO PUBLIC
  USING ((challan_id IN ( SELECT delivery_challans.id
   FROM delivery_challans
  WHERE (delivery_challans.tenant_id = ( SELECT profiles.tenant_id
           FROM profiles
          WHERE (profiles.id = ( SELECT auth.uid() AS uid)))))));
CREATE POLICY tenant_delivery_challans ON public.delivery_challans AS PERMISSIVE FOR ALL TO PUBLIC
  USING ((tenant_id = ( SELECT profiles.tenant_id
   FROM profiles
  WHERE (profiles.id = ( SELECT auth.uid() AS uid)))));
CREATE POLICY tenant_estimate_items ON public.estimate_items AS PERMISSIVE FOR ALL TO PUBLIC
  USING ((estimate_id IN ( SELECT estimates.id
   FROM estimates
  WHERE (estimates.tenant_id = ( SELECT profiles.tenant_id
           FROM profiles
          WHERE (profiles.id = ( SELECT auth.uid() AS uid)))))));
CREATE POLICY tenant_item_units ON public.item_units AS PERMISSIVE FOR ALL TO PUBLIC
  USING ((tenant_id = ( SELECT profiles.tenant_id
   FROM profiles
  WHERE (profiles.id = ( SELECT auth.uid() AS uid)))));
CREATE POLICY tenant_linked_payments ON public.linked_payments AS PERMISSIVE FOR ALL TO PUBLIC
  USING ((tenant_id = ( SELECT profiles.tenant_id
   FROM profiles
  WHERE (profiles.id = ( SELECT auth.uid() AS uid)))));
CREATE POLICY tenant_loan_accounts ON public.loan_accounts AS PERMISSIVE FOR ALL TO PUBLIC
  USING ((tenant_id = ( SELECT profiles.tenant_id
   FROM profiles
  WHERE (profiles.id = ( SELECT auth.uid() AS uid)))));
CREATE POLICY tenant_loan_transactions ON public.loan_transactions AS PERMISSIVE FOR ALL TO PUBLIC
  USING ((tenant_id = ( SELECT profiles.tenant_id
   FROM profiles
  WHERE (profiles.id = ( SELECT auth.uid() AS uid)))));
CREATE POLICY tenant_loyalty_config ON public.loyalty_config AS PERMISSIVE FOR ALL TO PUBLIC
  USING ((tenant_id = ( SELECT profiles.tenant_id
   FROM profiles
  WHERE (profiles.id = ( SELECT auth.uid() AS uid)))));
CREATE POLICY tenant_loyalty_transactions ON public.loyalty_transactions AS PERMISSIVE FOR ALL TO PUBLIC
  USING ((tenant_id = ( SELECT profiles.tenant_id
   FROM profiles
  WHERE (profiles.id = ( SELECT auth.uid() AS uid)))));
CREATE POLICY orders_tenant ON public.orders AS PERMISSIVE FOR ALL TO PUBLIC
  USING (((tenant_id = ( SELECT current_tenant_id() AS current_tenant_id)) OR ( SELECT is_global_admin() AS is_global_admin)))
  WITH CHECK (((tenant_id = ( SELECT current_tenant_id() AS current_tenant_id)) OR ( SELECT is_global_admin() AS is_global_admin)));
CREATE POLICY tenant_party_price_lists ON public.party_price_lists AS PERMISSIVE FOR ALL TO PUBLIC
  USING ((tenant_id = ( SELECT profiles.tenant_id
   FROM profiles
  WHERE (profiles.id = ( SELECT auth.uid() AS uid)))));
CREATE POLICY tenant_payment_terms ON public.payment_terms AS PERMISSIVE FOR ALL TO PUBLIC
  USING ((tenant_id = ( SELECT profiles.tenant_id
   FROM profiles
  WHERE (profiles.id = ( SELECT auth.uid() AS uid)))));
CREATE POLICY price_lists_tenant ON public.price_lists AS PERMISSIVE FOR ALL TO PUBLIC
  USING (((tenant_id = ( SELECT current_tenant_id() AS current_tenant_id)) OR ( SELECT is_global_admin() AS is_global_admin)))
  WITH CHECK (((tenant_id = ( SELECT current_tenant_id() AS current_tenant_id)) OR ( SELECT is_global_admin() AS is_global_admin)));
CREATE POLICY self_update ON public.profiles AS PERMISSIVE FOR UPDATE TO authenticated
  USING ((id = ( SELECT auth.uid() AS uid)));
CREATE POLICY tenant_po_items ON public.purchase_order_items AS PERMISSIVE FOR ALL TO PUBLIC
  USING ((po_id IN ( SELECT purchase_orders.id
   FROM purchase_orders
  WHERE (purchase_orders.tenant_id = ( SELECT profiles.tenant_id
           FROM profiles
          WHERE (profiles.id = ( SELECT auth.uid() AS uid)))))));
CREATE POLICY tenant_purchase_orders ON public.purchase_orders AS PERMISSIVE FOR ALL TO PUBLIC
  USING ((tenant_id = ( SELECT profiles.tenant_id
   FROM profiles
  WHERE (profiles.id = ( SELECT auth.uid() AS uid)))));
CREATE POLICY route_stops_delete ON public.route_stops AS PERMISSIVE FOR DELETE TO PUBLIC
  USING (((tenant_id = ( SELECT current_tenant_id() AS current_tenant_id)) OR ( SELECT is_global_admin() AS is_global_admin)));
CREATE POLICY route_stops_insert ON public.route_stops AS PERMISSIVE FOR INSERT TO PUBLIC
  WITH CHECK (((tenant_id = ( SELECT current_tenant_id() AS current_tenant_id)) OR ( SELECT is_global_admin() AS is_global_admin)));
CREATE POLICY route_stops_select ON public.route_stops AS PERMISSIVE FOR SELECT TO PUBLIC
  USING (((tenant_id = ( SELECT current_tenant_id() AS current_tenant_id)) OR ( SELECT is_global_admin() AS is_global_admin)));
CREATE POLICY route_stops_update ON public.route_stops AS PERMISSIVE FOR UPDATE TO PUBLIC
  USING (((tenant_id = ( SELECT current_tenant_id() AS current_tenant_id)) OR ( SELECT is_global_admin() AS is_global_admin)));
CREATE POLICY tenant_sale_order_items ON public.sale_order_items AS PERMISSIVE FOR ALL TO PUBLIC
  USING ((order_id IN ( SELECT sale_orders.id
   FROM sale_orders
  WHERE (sale_orders.tenant_id = ( SELECT profiles.tenant_id
           FROM profiles
          WHERE (profiles.id = ( SELECT auth.uid() AS uid)))))));
CREATE POLICY tenant_sale_orders ON public.sale_orders AS PERMISSIVE FOR ALL TO PUBLIC
  USING ((tenant_id = ( SELECT profiles.tenant_id
   FROM profiles
  WHERE (profiles.id = ( SELECT auth.uid() AS uid)))));
CREATE POLICY tenant_service_reminders ON public.service_reminders AS PERMISSIVE FOR ALL TO PUBLIC
  USING ((tenant_id = ( SELECT profiles.tenant_id
   FROM profiles
  WHERE (profiles.id = ( SELECT auth.uid() AS uid)))));
CREATE POLICY tenant_stock_transfer_items ON public.stock_transfer_items AS PERMISSIVE FOR ALL TO PUBLIC
  USING ((transfer_id IN ( SELECT stock_transfers.id
   FROM stock_transfers
  WHERE (stock_transfers.tenant_id = ( SELECT profiles.tenant_id
           FROM profiles
          WHERE (profiles.id = ( SELECT auth.uid() AS uid)))))));
CREATE POLICY tenant_stock_transfers ON public.stock_transfers AS PERMISSIVE FOR ALL TO PUBLIC
  USING ((tenant_id = ( SELECT profiles.tenant_id
   FROM profiles
  WHERE (profiles.id = ( SELECT auth.uid() AS uid)))));
CREATE POLICY tenant_tax_rates ON public.tax_rates AS PERMISSIVE FOR ALL TO PUBLIC
  USING ((tenant_id = ( SELECT profiles.tenant_id
   FROM profiles
  WHERE (profiles.id = ( SELECT auth.uid() AS uid)))));
CREATE POLICY tenant_tds_rates ON public.tds_rates AS PERMISSIVE FOR ALL TO PUBLIC
  USING ((tenant_id = ( SELECT profiles.tenant_id
   FROM profiles
  WHERE (profiles.id = ( SELECT auth.uid() AS uid)))));
CREATE POLICY global_admin_all ON public.tenant_invitations AS PERMISSIVE FOR ALL TO authenticated
  USING (( SELECT is_global_admin() AS is_global_admin));
CREATE POLICY tenant_terms_and_conditions ON public.terms_and_conditions AS PERMISSIVE FOR ALL TO PUBLIC
  USING ((tenant_id = ( SELECT profiles.tenant_id
   FROM profiles
  WHERE (profiles.id = ( SELECT auth.uid() AS uid)))));
CREATE POLICY user_self_read ON public.users AS PERMISSIVE FOR SELECT TO authenticated
  USING ((id = (( SELECT auth.uid() AS uid))::text));
CREATE POLICY tenant_warehouse_stock ON public.warehouse_stock AS PERMISSIVE FOR ALL TO PUBLIC
  USING ((tenant_id = ( SELECT profiles.tenant_id
   FROM profiles
  WHERE (profiles.id = ( SELECT auth.uid() AS uid)))));
CREATE POLICY tenant_warehouses ON public.warehouses AS PERMISSIVE FOR ALL TO PUBLIC
  USING ((tenant_id = ( SELECT profiles.tenant_id
   FROM profiles
  WHERE (profiles.id = ( SELECT auth.uid() AS uid)))));

-- ── dev_cleanup_02_realtime_members ─────────────────────────────────────────
ALTER PUBLICATION supabase_realtime ADD TABLE public.audit_log, public.budgets, public.users;

-- ── dev_cleanup_03_sales_bill_no_trigger ────────────────────────────────────
-- Only the trigger was dropped. Its function public.tg_sales_bill_no() was kept:
-- it is the invoice-compliance branch's POS bill numbering (calls
-- format_invoice_number, indian_fy_ist, ist_date_of, resolve_gst_registration_type).
CREATE TRIGGER trg_sales_bill_no BEFORE INSERT OR UPDATE OF bill_no ON public.sales FOR EACH ROW EXECUTE FUNCTION tg_sales_bill_no();
