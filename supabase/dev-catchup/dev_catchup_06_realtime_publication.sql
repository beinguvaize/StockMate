-- dev_catchup_06_realtime_publication (applied to dev 6 Dec 2026)
-- Production publishes these 8 tables; dev did not. Additive only.
-- Dev-only members audit_log, budgets, users stay (proposed for removal, awaiting the Director).
ALTER PUBLICATION supabase_realtime ADD TABLE public.clients, public.expenses, public.inventory_balances,
  public.invoices, public.orders, public.products, public.purchases, public.sales;
